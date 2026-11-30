import Foundation

/// Token breakdown across uncached input, cached prefix reads, and generated output.
///
/// Antigravity transcripts record `input_tokens` (newly processed uncached tokens),
/// `cache_read_tokens` (tokens served from the context cache), and `output_tokens`
/// separately, so total processed context is `inputTokens + cacheReadTokens`.
nonisolated struct AntigravityTokenCounts: Equatable, Sendable {
    var inputTokens: Int64
    var cacheReadTokens: Int64
    var outputTokens: Int64

    static let zero = AntigravityTokenCounts(inputTokens: 0, cacheReadTokens: 0, outputTokens: 0)

    init(inputTokens: Int64 = 0, cacheReadTokens: Int64 = 0, outputTokens: Int64 = 0) {
        self.inputTokens = max(0, inputTokens)
        self.cacheReadTokens = max(0, cacheReadTokens)
        self.outputTokens = max(0, outputTokens)
    }

    var promptTokens: Int64 {
        Self.saturatingAdd(inputTokens, cacheReadTokens)
    }

    var totalTokens: Int64 {
        Self.saturatingAdd(promptTokens, outputTokens)
    }

    /// Quota-equivalent tokens discounting cached prefix reads to 0.1x, matching
    /// context-cache billing weights so multi-turn agent loops do not Exhaust
    /// local budgets ten times faster than real server quotas.
    static let cacheReadQuotaWeight = 0.1

    var effectiveQuotaTokens: Int64 {
        let weightedCache = Int64((Double(cacheReadTokens) * Self.cacheReadQuotaWeight).rounded())
        return Self.saturatingAdd(Self.saturatingAdd(inputTokens, weightedCache), outputTokens)
    }

    var cacheHitFraction: Double? {
        let prompt = promptTokens
        guard prompt > 0 else { return nil }
        return min(1, max(0, Double(cacheReadTokens) / Double(prompt)))
    }

    var cacheHitPercent: Int? {
        cacheHitFraction.map { Int(($0 * 100).rounded()) }
    }

    mutating func add(_ other: AntigravityTokenCounts) {
        inputTokens = Self.saturatingAdd(inputTokens, other.inputTokens)
        cacheReadTokens = Self.saturatingAdd(cacheReadTokens, other.cacheReadTokens)
        outputTokens = Self.saturatingAdd(outputTokens, other.outputTokens)
    }

    static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int64.max : sum
    }
}

/// Antigravity separates quota into Gemini models and shared third-party Chat/Claude/GPT models.
nonisolated enum AntigravityQuotaPool: String, CaseIterable, Codable, Sendable {
    case gemini
    case chat

    static func classify(modelID: String) -> AntigravityQuotaPool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let chatMarkers = [
            "claude", "sonnet", "opus", "haiku", "gpt", "chat", "o1-", "o3-", "o4-"
        ]
        if chatMarkers.contains(where: { lower.contains($0) })
            || lower == "o1" || lower == "o3" || lower == "o4" {
            return .chat
        }
        return .gemini
    }
}

nonisolated enum AntigravityCalibrationError: Error, Equatable, Sendable {
    case invalidRemainingPercent
    case alreadyFull
    case noRecentUsage
}

/// User-configurable equivalent-token budgets (in millions of tokens, with
/// `cache_read_tokens` weighted at 0.1x) that convert local transcript consumption
/// into remaining-quota percentages when official `agy` CLI `statusLine` snapshots
/// are not present.
nonisolated struct AntigravityQuotaBudgets: Codable, Equatable, Sendable {
    var geminiFiveHourMillions: Double
    var geminiWeeklyMillions: Double
    var chatFiveHourMillions: Double
    var chatWeeklyMillions: Double

    static let defaultValue = AntigravityQuotaBudgets(
        geminiFiveHourMillions: 40,
        geminiWeeklyMillions: 200,
        chatFiveHourMillions: 20,
        chatWeeklyMillions: 100
    )

    static let maximumMillions: Double = 100_000

    init(
        geminiFiveHourMillions: Double = 40,
        geminiWeeklyMillions: Double = 200,
        chatFiveHourMillions: Double = 20,
        chatWeeklyMillions: Double = 100
    ) {
        self.geminiFiveHourMillions = Self.clamp(geminiFiveHourMillions)
        self.geminiWeeklyMillions = Self.clamp(geminiWeeklyMillions)
        self.chatFiveHourMillions = Self.clamp(chatFiveHourMillions)
        self.chatWeeklyMillions = Self.clamp(chatWeeklyMillions)
    }

    func normalized() -> AntigravityQuotaBudgets {
        AntigravityQuotaBudgets(
            geminiFiveHourMillions: geminiFiveHourMillions,
            geminiWeeklyMillions: geminiWeeklyMillions,
            chatFiveHourMillions: chatFiveHourMillions,
            chatWeeklyMillions: chatWeeklyMillions
        )
    }

    func budgetTokens(pool: AntigravityQuotaPool, isWeekly: Bool) -> Int64 {
        let millions: Double
        switch (pool, isWeekly) {
        case (.gemini, false): millions = geminiFiveHourMillions
        case (.gemini, true): millions = geminiWeeklyMillions
        case (.chat, false): millions = chatFiveHourMillions
        case (.chat, true): millions = chatWeeklyMillions
        }
        guard millions > 0 else { return 0 }
        return Int64((millions * 1_000_000).rounded())
    }

    mutating func setBudgetMillions(_ value: Double, pool: AntigravityQuotaPool, isWeekly: Bool) {
        let clamped = Self.clamp(value)
        switch (pool, isWeekly) {
        case (.gemini, false): geminiFiveHourMillions = clamped
        case (.gemini, true): geminiWeeklyMillions = clamped
        case (.chat, false): chatFiveHourMillions = clamped
        case (.chat, true): chatWeeklyMillions = clamped
        }
    }

    /// Infers the 100% equivalent-token budget (in millions) from observed rolling
    /// equivalent consumption and the remaining percentage currently shown in
    /// Antigravity's own usage panel.
    static func calibratedMillions(
        observedEffectiveTokens: Int64,
        currentRemainingPercent: Double
    ) -> Result<Double, AntigravityCalibrationError> {
        guard currentRemainingPercent.isFinite,
              currentRemainingPercent >= 0,
              currentRemainingPercent <= 100 else {
            return .failure(.invalidRemainingPercent)
        }
        guard currentRemainingPercent < 100 else {
            return .failure(.alreadyFull)
        }
        guard observedEffectiveTokens > 0 else {
            return .failure(.noRecentUsage)
        }

        let usedFraction = (100.0 - currentRemainingPercent) / 100.0
        guard usedFraction > 0 else {
            return .failure(.alreadyFull)
        }

        let observedMillions = Double(observedEffectiveTokens) / 1_000_000.0
        let rawBudgetMillions = observedMillions / usedFraction
        let rounded = (rawBudgetMillions * 100).rounded() / 100
        return .success(clamp(max(0.01, rounded)))
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(maximumMillions, max(0, value))
    }
}

/// Rolling consumption and earliest active timestamp for a single quota pool window.
nonisolated struct AntigravityWindowConsumption: Equatable, Sendable {
    var tokens: AntigravityTokenCounts
    var oldestEventAt: Date?

    static let zero = AntigravityWindowConsumption(tokens: .zero, oldestEventAt: nil)

    mutating func record(_ event: AntigravityTokenEvent) {
        tokens.add(event.tokens)
        if let existing = oldestEventAt {
            oldestEventAt = min(existing, event.timestamp)
        } else {
            oldestEventAt = event.timestamp
        }
    }
}

/// Precomputed rolling 5-hour and 7-day usage for both Antigravity model pools.
nonisolated struct AntigravityPoolRollingStats: Equatable, Sendable {
    var geminiFiveHour: AntigravityWindowConsumption
    var geminiWeekly: AntigravityWindowConsumption
    var chatFiveHour: AntigravityWindowConsumption
    var chatWeekly: AntigravityWindowConsumption

    static let zero = AntigravityPoolRollingStats(
        geminiFiveHour: .zero,
        geminiWeekly: .zero,
        chatFiveHour: .zero,
        chatWeekly: .zero
    )

    func consumption(pool: AntigravityQuotaPool, isWeekly: Bool) -> AntigravityWindowConsumption {
        switch (pool, isWeekly) {
        case (.gemini, false): return geminiFiveHour
        case (.gemini, true): return geminiWeekly
        case (.chat, false): return chatFiveHour
        case (.chat, true): return chatWeekly
        }
    }
}

/// Localized labels passed from the app layer into pure window construction.
nonisolated struct AntigravityWindowNames: Equatable, Sendable {
    let geminiFiveHour: String
    let geminiWeekly: String
    let chatFiveHour: String
    let chatWeekly: String

    static let englishDefaults = AntigravityWindowNames(
        geminiFiveHour: "Gemini 5h",
        geminiWeekly: "Gemini Weekly",
        chatFiveHour: "Chat / Claude 5h",
        chatWeekly: "Chat / Claude Weekly"
    )
}

/// Cumulative consumption for a single model identifier.
nonisolated struct AntigravityModelUsage: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let tokens: AntigravityTokenCounts
    let turnCount: Int
    let lastUsedAt: Date?
}

/// Token consumption aggregated across standard local-calendar and rolling windows.
nonisolated struct AntigravityPeriodOverview: Equatable, Sendable {
    let today: AntigravityTokenCounts
    let sevenDays: AntigravityTokenCounts
    let thirtyDays: AntigravityTokenCounts
    let lifetime: AntigravityTokenCounts

    static let zero = AntigravityPeriodOverview(
        today: .zero,
        sevenDays: .zero,
        thirtyDays: .zero,
        lifetime: .zero
    )
}

/// Active CLI session context-window occupancy reported via `statusLine`.
nonisolated struct AntigravityStatusLineContext: Equatable, Sendable {
    let usedTokens: Int64
    let windowSize: Int64
    let usedPercent: Double
}

/// Parsed snapshot from `agy` CLI's documented `statusLine` JSON hook.
nonisolated struct AntigravityStatusLineSnapshot: Equatable, Sendable {
    let planTier: String?
    let activeModelID: String?
    let activeModelDisplayName: String?
    let agentState: String?
    let windows: [UsageWindow]
    let contextWindow: AntigravityStatusLineContext?
    let estimatedSessionUSD: Double?
    let updatedAt: Date
}

/// Combined Antigravity telemetry from local conversation logs and optional CLI statusLine.
nonisolated struct AntigravityTelemetrySnapshot: Equatable, Sendable {
    let periods: AntigravityPeriodOverview
    let poolRolling: AntigravityPoolRollingStats
    let modelsThirtyDays: [AntigravityModelUsage]
    let modelsAllTime: [AntigravityModelUsage]
    let tokenUsage: TokenUsageSnapshot
    let conversationCount: Int
    let statusLine: AntigravityStatusLineSnapshot?
    let hasTranscriptDirectory: Bool
    let fetchedAt: Date

    var hasOfficialQuotaWindows: Bool {
        guard let statusLine else { return false }
        return !statusLine.windows.isEmpty
    }

    var windows: [UsageWindow] {
        resolvedWindows(budgets: .defaultValue, names: .englishDefaults)
    }

    /// Official `agy` CLI `statusLine` quota windows take priority when present;
    /// otherwise local 5-hour and weekly token budgets provide remaining-quota bars.
    func resolvedWindows(
        budgets: AntigravityQuotaBudgets,
        names: AntigravityWindowNames
    ) -> [UsageWindow] {
        if let official = statusLine?.windows, !official.isEmpty {
            return official.map { window in
                guard let localized = Self.localizedOfficialName(for: window.id, names: names) else {
                    return window
                }
                return UsageWindow(
                    id: window.id,
                    name: localized,
                    usedPercent: window.usedPercent,
                    windowDurationMins: window.windowDurationMins,
                    resetsAt: window.resetsAt,
                    isDurationDerived: window.isDurationDerived
                )
            }
        }

        let specs: [(id: String, name: String, pool: AntigravityQuotaPool, isWeekly: Bool, durationMins: Int)] = [
            ("antigravity-gemini-5h", names.geminiFiveHour, .gemini, false, 300),
            ("antigravity-gemini-weekly", names.geminiWeekly, .gemini, true, 7 * 24 * 60),
            ("antigravity-chat-5h", names.chatFiveHour, .chat, false, 300),
            ("antigravity-chat-weekly", names.chatWeekly, .chat, true, 7 * 24 * 60)
        ]

        return specs.compactMap { spec in
            let budget = budgets.budgetTokens(pool: spec.pool, isWeekly: spec.isWeekly)
            guard budget > 0 else { return nil }
            let usage = poolRolling.consumption(pool: spec.pool, isWeekly: spec.isWeekly)
            let usedTokens = usage.tokens.effectiveQuotaTokens
            let usedPercent = min(100, max(0, Int((Double(usedTokens) / Double(budget) * 100).rounded())))
            let resetsAt: Date? = {
                guard usedTokens > 0, let oldest = usage.oldestEventAt else { return nil }
                return oldest.addingTimeInterval(Double(spec.durationMins) * 60)
            }()
            return UsageWindow(
                id: spec.id,
                name: spec.name,
                usedPercent: usedPercent,
                windowDurationMins: spec.durationMins,
                resetsAt: resetsAt,
                isDurationDerived: false
            )
        }
    }

    /// CLI `statusLine` updates only while an `agy` session emits events, so mark
    /// its quota rings stale once the snapshot ages past the active threshold.
    func isStatusLineStale(at now: Date, maxAge: TimeInterval = 30 * 60) -> Bool {
        guard let statusLine, !statusLine.windows.isEmpty else { return false }
        return now.timeIntervalSince(statusLine.updatedAt) > maxAge
    }

    private static func localizedOfficialName(
        for windowID: String,
        names: AntigravityWindowNames
    ) -> String? {
        let lower = windowID.lowercased()
        let isChat = lower.contains("claude") || lower.contains("chat") || lower.contains("gpt")
        let isGemini = lower.contains("gemini")
        let isFiveHour = lower.contains("5h") || lower.contains("5-hour") || lower.contains("five_hour") || lower.contains("rolling")
        let isWeekly = lower.contains("weekly") || lower.contains("7d") || lower.hasSuffix("-week")

        switch (isGemini, isChat, isFiveHour, isWeekly) {
        case (true, false, true, false): return names.geminiFiveHour
        case (true, false, false, true): return names.geminiWeekly
        case (_, true, true, false): return names.chatFiveHour
        case (_, true, false, true): return names.chatWeekly
        default: return nil
        }
    }
}

/// One model planner turn extracted from a conversation transcript.
nonisolated struct AntigravityTokenEvent: Equatable, Sendable {
    let timestamp: Date
    let modelID: String
    let tokens: AntigravityTokenCounts
}

/// Cached summary of one `transcript.jsonl` file so unchanged conversations need no re-read.
nonisolated struct AntigravityConversationRecord: Equatable, Sendable {
    let events: [AntigravityTokenEvent]
    let longestTurnSeconds: Int64
}

nonisolated enum AntigravityModelFormatter {
    private static let effortTokens: Set<String> = [
        "minimal", "low", "medium", "high", "thinking"
    ]

    private static let uppercaseTokens: [String: String] = [
        "ai": "AI",
        "gpt": "GPT",
        "cli": "CLI"
    ]

    /// Turns raw model slugs such as `gemini-4-carbon-medium` into readable labels
    /// such as `Gemini 4 Carbon (Medium)`.
    static func displayName(for rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Unknown" }

        var parts = trimmed
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .map(String.init)
        guard !parts.isEmpty else { return trimmed }

        var suffixEffort: String?
        if parts.count >= 3, let last = parts.last?.lowercased(), effortTokens.contains(last) {
            parts.removeLast()
            suffixEffort = formatWord(last)
        }

        let base = parts.map(formatWord).joined(separator: " ")
        if let suffixEffort {
            return "\(base) (\(suffixEffort))"
        }
        return base
    }

    private static func formatWord(_ token: String) -> String {
        let lower = token.lowercased()
        if let mapped = uppercaseTokens[lower] {
            return mapped
        }
        guard let first = lower.first else { return token }
        if first.isNumber {
            return token
        }
        return String(first).uppercased() + lower.dropFirst()
    }
}

nonisolated enum AntigravityStatusLineError: Error, Equatable {
    case invalidPayload
}

/// Parses the JSON payload piped to `statusLine` commands by the Antigravity CLI (`agy`).
nonisolated enum AntigravityStatusLineParser {
    static func parse(
        _ data: Data,
        updatedAt: Date = Date(),
        calendar: Calendar = .current
    ) throws -> AntigravityStatusLineSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AntigravityStatusLineError.invalidPayload
        }

        let planTier = nonEmptyString(root["plan_tier"] ?? root["planTier"])
        let agentState = nonEmptyString(root["agent_state"] ?? root["agentState"])

        let activeModelID: String?
        let activeModelDisplayName: String?
        if let modelDict = root["model"] as? [String: Any] {
            activeModelID = nonEmptyString(modelDict["id"])
            activeModelDisplayName = nonEmptyString(
                modelDict["display_name"] ?? modelDict["displayName"]
            ) ?? activeModelID.map(AntigravityModelFormatter.displayName(for:))
        } else if let modelString = nonEmptyString(root["model"]) {
            activeModelID = modelString
            activeModelDisplayName = AntigravityModelFormatter.displayName(for: modelString)
        } else {
            activeModelID = nil
            activeModelDisplayName = nil
        }

        let contextWindow = parseContextWindow(
            root["context_window"] ?? root["contextWindow"]
        )
        let estimatedSessionUSD = parseCostUSD(root["cost"])
        let windows = parseQuotaWindows(
            root["quota"],
            updatedAt: updatedAt,
            calendar: calendar
        )

        let payloadTimestamp = parseDate(root["timestamp"] ?? root["updated_at"]) ?? updatedAt

        return AntigravityStatusLineSnapshot(
            planTier: planTier,
            activeModelID: activeModelID,
            activeModelDisplayName: activeModelDisplayName,
            agentState: agentState,
            windows: windows,
            contextWindow: contextWindow,
            estimatedSessionUSD: estimatedSessionUSD,
            updatedAt: payloadTimestamp
        )
    }

    /// Snippet for `~/.gemini/antigravity-cli/settings.json` that forwards `agy`
    /// status updates to HalfTank's local snapshot file without extra dependencies.
    static func recommendedSettingsSnippet(snapshotPath: String) -> String {
        let escapedPath = snapshotPath.replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "statusLine": {
            "type": "command",
            "command": "tee \\"\(escapedPath)\\" >/dev/null"
          }
        }
        """
    }

    private static func parseContextWindow(_ raw: Any?) -> AntigravityStatusLineContext? {
        guard let dict = raw as? [String: Any] else { return nil }
        let windowSize = int64Value(dict["context_window_size"] ?? dict["contextWindowSize"]) ?? 0
        let input = int64Value(dict["total_input_tokens"] ?? dict["totalInputTokens"]) ?? 0
        let output = int64Value(dict["total_output_tokens"] ?? dict["totalOutputTokens"]) ?? 0
        let usedTokens = AntigravityTokenCounts.saturatingAdd(input, output)

        let usedPercent: Double
        if let pct = doubleValue(dict["used_percentage"] ?? dict["usedPercentage"]) {
            usedPercent = min(100, max(0, pct))
        } else if let rem = doubleValue(dict["remaining_percentage"] ?? dict["remainingPercentage"]) {
            usedPercent = min(100, max(0, 100 - rem))
        } else if windowSize > 0 {
            usedPercent = min(100, max(0, Double(usedTokens) / Double(windowSize) * 100))
        } else {
            return nil
        }

        guard windowSize > 0 || usedTokens > 0 || usedPercent > 0 else { return nil }
        return AntigravityStatusLineContext(
            usedTokens: usedTokens,
            windowSize: windowSize,
            usedPercent: usedPercent
        )
    }

    private static func parseCostUSD(_ raw: Any?) -> Double? {
        guard let dict = raw as? [String: Any],
              let usd = doubleValue(dict["total_usd"] ?? dict["totalUsd"]),
              usd >= 0 else {
            return nil
        }
        return usd
    }

    private static func parseQuotaWindows(
        _ raw: Any?,
        updatedAt: Date,
        calendar: Calendar
    ) -> [UsageWindow] {
        var entries: [(key: String, body: [String: Any])] = []
        if let dict = raw as? [String: Any] {
            for (key, value) in dict {
                if let body = value as? [String: Any] {
                    entries.append((key, body))
                }
            }
        } else if let list = raw as? [[String: Any]] {
            for (index, body) in list.enumerated() {
                let key = nonEmptyString(body["id"] ?? body["key"] ?? body["name"])
                    ?? "window-\(index)"
                entries.append((key, body))
            }
        }

        let mapped = entries.compactMap { entry -> UsageWindow? in
            makeWindow(key: entry.key, body: entry.body, updatedAt: updatedAt, calendar: calendar)
        }

        return mapped.sorted { lhs, rhs in
            let leftRank = poolSortRank(for: lhs.id)
            let rightRank = poolSortRank(for: rhs.id)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            let leftDuration = lhs.windowDurationMins ?? Int.max
            let rightDuration = rhs.windowDurationMins ?? Int.max
            if leftDuration != rightDuration {
                return leftDuration < rightDuration
            }
            return lhs.id < rhs.id
        }
    }

    private static func poolSortRank(for id: String) -> Int {
        let lower = id.lowercased()
        if lower.contains("gemini") { return 0 }
        if lower.contains("claude") || lower.contains("chat") || lower.contains("gpt") { return 1 }
        return 2
    }

    private static func makeWindow(
        key: String,
        body: [String: Any],
        updatedAt: Date,
        calendar: Calendar
    ) -> UsageWindow? {
        let usedPercent: Int
        if let fraction = doubleValue(body["remaining_fraction"] ?? body["remainingFraction"]) {
            let clamped = min(1, max(0, fraction))
            let remaining = Int((clamped * 100).rounded())
            usedPercent = 100 - remaining
        } else if let remaining = doubleValue(body["remaining_percentage"] ?? body["remainingPercentage"]) {
            let clamped = min(100, max(0, Int(remaining.rounded())))
            usedPercent = 100 - clamped
        } else if let used = doubleValue(body["used_percentage"] ?? body["usedPercentage"] ?? body["percent"]) {
            usedPercent = min(100, max(0, Int(used.rounded())))
        } else {
            return nil
        }

        let resetsAt: Date?
        if let explicitDate = parseDate(
            body["reset_time"] ?? body["resetTime"] ?? body["resets_at"] ?? body["resetsAt"]
        ) {
            resetsAt = explicitDate
        } else if let seconds = doubleValue(body["reset_in_seconds"] ?? body["resetInSeconds"]),
                  seconds >= 0 {
            resetsAt = updatedAt.addingTimeInterval(seconds)
        } else {
            resetsAt = nil
        }

        let (durationMins, isDerived) = resolveDuration(
            key: key,
            body: body,
            resetsAt: resetsAt,
            calendar: calendar
        )
        let displayName = nonEmptyString(body["name"] ?? body["label"] ?? body["title"])
            ?? humanizeWindowKey(key)

        return UsageWindow(
            id: "antigravity-\(key)",
            name: displayName,
            usedPercent: usedPercent,
            windowDurationMins: durationMins,
            resetsAt: resetsAt,
            isDurationDerived: isDerived
        )
    }

    private static func resolveDuration(
        key: String,
        body: [String: Any],
        resetsAt: Date?,
        calendar: Calendar
    ) -> (Int?, Bool) {
        if let mins = intValue(body["window_duration_mins"] ?? body["windowDurationMins"]), mins > 0 {
            return (mins, false)
        }
        if let secs = intValue(body["duration_seconds"] ?? body["durationSeconds"]), secs > 0 {
            return (max(1, secs / 60), false)
        }

        let lower = key.lowercased()
        if lower.contains("5h") || lower.contains("5-hour") || lower.contains("five_hour") || lower.contains("rolling") {
            return (300, false)
        }
        if lower.contains("24h") || lower.contains("daily") {
            return (24 * 60, false)
        }
        if lower.contains("weekly") || lower.contains("7d") || lower.hasSuffix("-week") || lower == "week" {
            return (7 * 24 * 60, false)
        }
        if lower.contains("monthly") || lower.hasSuffix("-month") || lower == "month" {
            guard let resetsAt,
                  let start = calendar.date(byAdding: .month, value: -1, to: resetsAt) else {
                return (nil, true)
            }
            let minutes = Int((resetsAt.timeIntervalSince(start) / 60).rounded())
            return (minutes > 0 ? minutes : nil, true)
        }
        return (nil, false)
    }

    private static func humanizeWindowKey(_ key: String) -> String {
        let parts = key
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .map(String.init)
        guard !parts.isEmpty else { return key }
        return parts.map { part in
            let lower = part.lowercased()
            switch lower {
            case "5h": return "5h"
            case "24h": return "24h"
            case "7d": return "7d"
            case "ai": return "AI"
            case "gpt": return "GPT"
            default:
                guard let first = lower.first else { return part }
                return String(first).uppercased() + lower.dropFirst()
            }
        }.joined(separator: " ")
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        switch raw {
        case let value as Double: return value
        case let value as Int: return Double(value)
        case let value as Int64: return Double(value)
        case let value as NSNumber: return value.doubleValue
        case let text as String: return Double(text)
        default: return nil
        }
    }

    private static func intValue(_ raw: Any?) -> Int? {
        doubleValue(raw).map { Int($0.rounded()) }
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        switch raw {
        case let value as Int64: return value
        case let value as Int: return Int64(value)
        case let value as Double: return Int64(value.rounded())
        case let value as NSNumber: return value.int64Value
        case let text as String: return Int64(text)
        default: return nil
        }
    }

    static func parseDate(_ raw: Any?) -> Date? {
        switch raw {
        case let text as String:
            if let iso = parseISO8601(text) { return iso }
            if let numeric = Double(text) { return epochDate(numeric) }
            return nil
        case let number as Double:
            return epochDate(number)
        case let number as Int:
            return epochDate(Double(number))
        case let number as Int64:
            return epochDate(Double(number))
        default:
            return nil
        }
    }

    private static func epochDate(_ raw: Double) -> Date? {
        guard raw > 0 else { return nil }
        if raw > 1_000_000_000_000_000 { return Date(timeIntervalSince1970: raw / 1_000_000) }
        if raw > 100_000_000_000 { return Date(timeIntervalSince1970: raw / 1_000) }
        return Date(timeIntervalSince1970: raw)
    }

    static func parseISO8601(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}

/// Stateless parser and aggregator for Antigravity JSONL conversation transcripts.
nonisolated enum AntigravityTranscriptParser {
    private struct StepEnvelope: Decodable {
        let type: String?
        let created_at: String?
        let model: String?
        let input_tokens: Int64?
        let cache_read_tokens: Int64?
        let cache_creation_input_tokens: Int64?
        let output_tokens: Int64?
        let thinking_tokens: Int64?
    }

    static func parseTranscript(_ data: Data) -> AntigravityConversationRecord {
        let decoder = JSONDecoder()
        var events: [AntigravityTokenEvent] = []
        var currentTurnStart: Date?
        var currentTurnEnd: Date?
        var longestTurnSeconds: Int64 = 0

        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuffer.count
            var lineStart = 0

            for index in 0...count {
                let isEnd = index == count
                guard isEnd || base[index] == 0x0A else { continue }

                var lineLength = index - lineStart
                if lineLength > 0, base[lineStart + lineLength - 1] == 0x0D {
                    lineLength -= 1
                }
                defer { lineStart = index + 1 }
                guard lineLength > 2 else { continue }

                let lineData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: lineStart)),
                                    count: lineLength,
                                    deallocator: .none)
                guard let step = try? decoder.decode(StepEnvelope.self, from: lineData) else {
                    continue
                }

                let stepDate = step.created_at.flatMap(AntigravityStatusLineParser.parseISO8601)

                if step.type == "USER_INPUT" {
                    if let start = currentTurnStart, let end = currentTurnEnd {
                        let elapsed = Int64(max(0, end.timeIntervalSince(start)).rounded())
                        longestTurnSeconds = max(longestTurnSeconds, elapsed)
                    }
                    currentTurnStart = stepDate
                    currentTurnEnd = stepDate
                    continue
                }

                if let stepDate, currentTurnStart != nil {
                    currentTurnEnd = stepDate
                }

                let input = step.input_tokens ?? 0
                let cacheRead = AntigravityTokenCounts.saturatingAdd(
                    step.cache_read_tokens ?? 0,
                    step.cache_creation_input_tokens ?? 0
                )
                let output = AntigravityTokenCounts.saturatingAdd(
                    step.output_tokens ?? 0,
                    step.thinking_tokens ?? 0
                )

                let counts = AntigravityTokenCounts(
                    inputTokens: input,
                    cacheReadTokens: cacheRead,
                    outputTokens: output
                )
                guard counts.totalTokens > 0, let timestamp = stepDate else { continue }

                let modelID = (step.model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                    $0.isEmpty ? nil : $0
                } ?? "unknown"

                events.append(AntigravityTokenEvent(
                    timestamp: timestamp,
                    modelID: modelID,
                    tokens: counts
                ))
            }
        }

        if let start = currentTurnStart, let end = currentTurnEnd {
            let elapsed = Int64(max(0, end.timeIntervalSince(start)).rounded())
            longestTurnSeconds = max(longestTurnSeconds, elapsed)
        }

        return AntigravityConversationRecord(
            events: events,
            longestTurnSeconds: longestTurnSeconds
        )
    }

    static func aggregate(
        records: [AntigravityConversationRecord],
        statusLine: AntigravityStatusLineSnapshot?,
        hasTranscriptDirectory: Bool,
        now: Date = Date(),
        localCalendar: Calendar = .current
    ) -> AntigravityTelemetrySnapshot {
        let startOfToday = localCalendar.startOfDay(for: now)
        let fiveHoursCutoff = now.addingTimeInterval(-5 * 60 * 60)
        let sevenDaysCutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let thirtyDaysCutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)

        var today = AntigravityTokenCounts.zero
        var sevenDays = AntigravityTokenCounts.zero
        var thirtyDays = AntigravityTokenCounts.zero
        var lifetime = AntigravityTokenCounts.zero
        var poolRolling = AntigravityPoolRollingStats.zero

        struct ModelAccumulator {
            var tokens = AntigravityTokenCounts.zero
            var turnCount = 0
            var lastUsedAt: Date?
        }

        var models30d: [String: ModelAccumulator] = [:]
        var modelsAll: [String: ModelAccumulator] = [:]
        var dailyTotalsUTC: [String: Int64] = [:]
        var longestTurnSeconds: Int64 = 0
        var activeConversationCount = 0

        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!

        for record in records {
            if !record.events.isEmpty {
                activeConversationCount += 1
            }
            longestTurnSeconds = max(longestTurnSeconds, record.longestTurnSeconds)

            for event in record.events {
                lifetime.add(event.tokens)
                let pool = AntigravityQuotaPool.classify(modelID: event.modelID)

                if event.timestamp >= fiveHoursCutoff && event.timestamp <= now {
                    switch pool {
                    case .gemini: poolRolling.geminiFiveHour.record(event)
                    case .chat: poolRolling.chatFiveHour.record(event)
                    }
                }
                if event.timestamp >= startOfToday {
                    today.add(event.tokens)
                }
                if event.timestamp >= sevenDaysCutoff {
                    sevenDays.add(event.tokens)
                    if event.timestamp <= now {
                        switch pool {
                        case .gemini: poolRolling.geminiWeekly.record(event)
                        case .chat: poolRolling.chatWeekly.record(event)
                        }
                    }
                }
                if event.timestamp >= thirtyDaysCutoff {
                    thirtyDays.add(event.tokens)
                    var acc30 = models30d[event.modelID, default: ModelAccumulator()]
                    acc30.tokens.add(event.tokens)
                    acc30.turnCount += 1
                    if let existing = acc30.lastUsedAt {
                        acc30.lastUsedAt = max(existing, event.timestamp)
                    } else {
                        acc30.lastUsedAt = event.timestamp
                    }
                    models30d[event.modelID] = acc30
                }

                var accAll = modelsAll[event.modelID, default: ModelAccumulator()]
                accAll.tokens.add(event.tokens)
                accAll.turnCount += 1
                if let existing = accAll.lastUsedAt {
                    accAll.lastUsedAt = max(existing, event.timestamp)
                } else {
                    accAll.lastUsedAt = event.timestamp
                }
                modelsAll[event.modelID] = accAll

                let dayKey = utcDateString(for: event.timestamp, calendar: utcCalendar)
                let currentDay = dailyTotalsUTC[dayKey] ?? 0
                dailyTotalsUTC[dayKey] = AntigravityTokenCounts.saturatingAdd(
                    currentDay,
                    event.tokens.totalTokens
                )
            }
        }

        let knownDisplayName: [String: String] = {
            guard let id = statusLine?.activeModelID,
                  let name = statusLine?.activeModelDisplayName else { return [:] }
            return [id: name]
        }()

        func buildModelList(_ map: [String: ModelAccumulator]) -> [AntigravityModelUsage] {
            map.map { id, acc in
                AntigravityModelUsage(
                    id: id,
                    displayName: knownDisplayName[id] ?? AntigravityModelFormatter.displayName(for: id),
                    tokens: acc.tokens,
                    turnCount: acc.turnCount,
                    lastUsedAt: acc.lastUsedAt
                )
            }
            .sorted { lhs, rhs in
                if lhs.tokens.totalTokens != rhs.tokens.totalTokens {
                    return lhs.tokens.totalTokens > rhs.tokens.totalTokens
                }
                return lhs.id < rhs.id
            }
        }

        let sortedBuckets = dailyTotalsUTC
            .filter { $0.value > 0 }
            .sorted { $0.key < $1.key }
            .map { TokenUsageDailyBucket(startDate: $0.key, tokens: $0.value) }

        let peakDaily = sortedBuckets.map(\.tokens).max()
        let (currentStreak, longestStreak) = computeStreaks(
            dayStrings: sortedBuckets.map(\.startDate),
            now: now,
            utcCalendar: utcCalendar
        )

        let summary = TokenUsageSummary(
            lifetimeTokens: lifetime.totalTokens > 0 ? lifetime.totalTokens : nil,
            peakDailyTokens: peakDaily,
            currentStreakDays: sortedBuckets.isEmpty ? nil : currentStreak,
            longestStreakDays: sortedBuckets.isEmpty ? nil : longestStreak,
            longestRunningTurnSeconds: longestTurnSeconds > 0 ? longestTurnSeconds : nil
        )

        let tokenSnapshot = TokenUsageSnapshot(
            dailyBuckets: sortedBuckets,
            summary: summary,
            fetchedAt: now
        )

        return AntigravityTelemetrySnapshot(
            periods: AntigravityPeriodOverview(
                today: today,
                sevenDays: sevenDays,
                thirtyDays: thirtyDays,
                lifetime: lifetime
            ),
            poolRolling: poolRolling,
            modelsThirtyDays: buildModelList(models30d),
            modelsAllTime: buildModelList(modelsAll),
            tokenUsage: tokenSnapshot,
            conversationCount: activeConversationCount,
            statusLine: statusLine,
            hasTranscriptDirectory: hasTranscriptDirectory,
            fetchedAt: now
        )
    }

    private static func utcDateString(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func parseUTCDateString(_ value: String, calendar: Calendar) -> Date? {
        let parts = value.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return nil
        }
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
    }

    private static func computeStreaks(
        dayStrings: [String],
        now: Date,
        utcCalendar: Calendar
    ) -> (current: Int64, longest: Int64) {
        let dates = dayStrings.compactMap { parseUTCDateString($0, calendar: utcCalendar) }.sorted()
        guard !dates.isEmpty else { return (0, 0) }

        var longest: Int64 = 1
        var run: Int64 = 1
        for index in 1..<dates.count {
            let diff = utcCalendar.dateComponents([.day], from: dates[index - 1], to: dates[index]).day ?? 0
            if diff == 1 {
                run += 1
                longest = max(longest, run)
            } else if diff > 1 {
                run = 1
            }
        }

        let todayStart = utcCalendar.startOfDay(for: now)
        guard let lastActive = dates.last else { return (0, longest) }
        let gapFromToday = utcCalendar.dateComponents([.day], from: lastActive, to: todayStart).day ?? 99
        // A streak stays alive across UTC midnight until the current day ends without use.
        guard gapFromToday == 0 || gapFromToday == 1 else {
            return (0, longest)
        }

        var current: Int64 = 1
        var cursor = dates.count - 1
        while cursor > 0 {
            let diff = utcCalendar.dateComponents([.day], from: dates[cursor - 1], to: dates[cursor]).day ?? 0
            if diff == 1 {
                current += 1
                cursor -= 1
            } else if diff == 0 {
                cursor -= 1
            } else {
                break
            }
        }
        return (current, longest)
    }
}
