import XCTest
@testable import CodexMeterCore

final class AntigravityTests: XCTestCase {
    func testTokenCountsComputePromptTotalAndCacheHitRate() {
        let counts = AntigravityTokenCounts(
            inputTokens: 16_404,
            cacheReadTokens: 20_076,
            outputTokens: 342
        )

        XCTAssertEqual(counts.promptTokens, 36_480)
        XCTAssertEqual(counts.totalTokens, 36_822)
        // 16,404 + round(20,076 * 0.1) + 342 = 16,404 + 2,008 + 342 = 18,754
        XCTAssertEqual(counts.effectiveQuotaTokens, 18_754)
        XCTAssertEqual(counts.cacheHitPercent, 55)
        XCTAssertNil(AntigravityTokenCounts.zero.cacheHitFraction)
    }

    func testBudgetCalibrationInfersCapAndValidatesEdgeCases() throws {
        // 3.6M effective tokens with 85% remaining (15% used) implies a 24.0M cap.
        let calibrated = try AntigravityQuotaBudgets.calibratedMillions(
            observedEffectiveTokens: 3_600_000,
            currentRemainingPercent: 85
        ).get()
        XCTAssertEqual(calibrated, 24.0, accuracy: 0.001)

        XCTAssertEqual(
            AntigravityQuotaBudgets.calibratedMillions(
                observedEffectiveTokens: 3_600_000,
                currentRemainingPercent: 100
            ),
            .failure(.alreadyFull)
        )
        XCTAssertEqual(
            AntigravityQuotaBudgets.calibratedMillions(
                observedEffectiveTokens: 0,
                currentRemainingPercent: 80
            ),
            .failure(.noRecentUsage)
        )
        XCTAssertEqual(
            AntigravityQuotaBudgets.calibratedMillions(
                observedEffectiveTokens: 1_000_000,
                currentRemainingPercent: -5
            ),
            .failure(.invalidRemainingPercent)
        )
    }

    func testQuotaPoolClassifiesGeminiAndChatModels() {
        XCTAssertEqual(AntigravityQuotaPool.classify(modelID: "gemini-4-carbon-medium"), .gemini)
        XCTAssertEqual(AntigravityQuotaPool.classify(modelID: "gemini-3.7-flash"), .gemini)
        XCTAssertEqual(AntigravityQuotaPool.classify(modelID: "claude-sonnet-4-5"), .chat)
        XCTAssertEqual(AntigravityQuotaPool.classify(modelID: "gpt-5-high"), .chat)
        XCTAssertEqual(AntigravityQuotaPool.classify(modelID: "o3-mini"), .chat)
    }

    func testModelFormatterHumanizesSlugsAndEffortTiers() {
        XCTAssertEqual(
            AntigravityModelFormatter.displayName(for: "gemini-4-carbon-medium"),
            "Gemini 4 Carbon (Medium)"
        )
        XCTAssertEqual(
            AntigravityModelFormatter.displayName(for: "gemini-3.7-flash"),
            "Gemini 3.7 Flash"
        )
        XCTAssertEqual(
            AntigravityModelFormatter.displayName(for: "gpt-5-high"),
            "GPT 5 (High)"
        )
    }

    func testTranscriptParserExtractsTurnsModelsCacheDailyStreaksAndBudgetWindows() throws {
        let lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-11-28T10:00:00Z","content":"hi"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-11-28T10:00:45Z","model":"claude-sonnet-4-5","input_tokens":500000,"cache_read_tokens":500000,"output_tokens":0}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"2026-11-28T10:01:00Z","content":"tool output"}"#,
            #"{"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-11-29T16:00:00Z","content":"next"}"#,
            #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-11-29T16:02:00Z","model":"gemini-4-carbon-medium","input_tokens":500000,"cache_read_tokens":1500000,"output_tokens":0}"#,
            "not-json-at-all"
        ].joined(separator: "\n")

        let record = AntigravityTranscriptParser.parseTranscript(Data(lines.utf8))
        XCTAssertEqual(record.events.count, 2)
        XCTAssertEqual(record.longestTurnSeconds, 120)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try XCTUnwrap(AntigravityStatusLineParser.parseISO8601("2026-11-29T18:00:00Z"))

        let snapshot = AntigravityTranscriptParser.aggregate(
            records: [record],
            statusLine: nil,
            hasTranscriptDirectory: true,
            now: now,
            localCalendar: utc
        )

        XCTAssertFalse(snapshot.hasOfficialQuotaWindows)
        XCTAssertEqual(snapshot.conversationCount, 1)
        XCTAssertEqual(snapshot.periods.today.totalTokens, 2_000_000)
        XCTAssertEqual(snapshot.periods.today.cacheHitPercent, 75)
        XCTAssertEqual(snapshot.periods.sevenDays.totalTokens, 3_000_000)
        XCTAssertEqual(snapshot.modelsThirtyDays.map(\.id), ["gemini-4-carbon-medium", "claude-sonnet-4-5"])
        XCTAssertEqual(snapshot.tokenUsage.dailyBuckets?.count, 2)
        XCTAssertEqual(snapshot.tokenUsage.summary.currentStreakDays, 2)
        XCTAssertEqual(snapshot.tokenUsage.summary.longestRunningTurnSeconds, 120)

        // Default budgets are disabled (0) so no synthetic 5h/weekly bars appear
        // unless official statusLine quota exists or the user configures a budget.
        XCTAssertTrue(
            snapshot.resolvedWindows(budgets: .defaultValue, names: .englishDefaults).isEmpty
        )

        let budgets = AntigravityQuotaBudgets(
            geminiFiveHourMillions: 6.5,
            geminiWeeklyMillions: 13.0,
            chatFiveHourMillions: 5,
            chatWeeklyMillions: 5.5
        )
        let windows = snapshot.resolvedWindows(budgets: budgets, names: .englishDefaults)
        XCTAssertEqual(windows.map(\.id), [
            "antigravity-gemini-5h",
            "antigravity-gemini-weekly",
            "antigravity-chat-5h",
            "antigravity-chat-weekly"
        ])
        // Gemini effective: 500k + 0.1 * 1.5M = 650k of 6.5M -> 10% used -> 90% remaining.
        XCTAssertEqual(windows[0].remainingPercent, 90)
        XCTAssertEqual(
            windows[0].resetsAt,
            try XCTUnwrap(AntigravityStatusLineParser.parseISO8601("2026-11-29T21:02:00Z"))
        )
        // 650k of 13.0M Gemini weekly budget -> 5% used -> 95% remaining.
        XCTAssertEqual(windows[1].remainingPercent, 95)
        // Chat had no usage in the last 5h -> 100% remaining, nil reset.
        XCTAssertEqual(windows[2].remainingPercent, 100)
        XCTAssertNil(windows[2].resetsAt)
        // Chat effective: 500k + 0.1 * 500k = 550k of 5.5M -> 10% used -> 90% remaining.
        XCTAssertEqual(windows[3].remainingPercent, 90)

        // Setting a pool budget to 0 hides that bar.
        let geminiOnly = AntigravityQuotaBudgets(
            geminiFiveHourMillions: 10,
            geminiWeeklyMillions: 20,
            chatFiveHourMillions: 0,
            chatWeeklyMillions: 0
        )
        XCTAssertEqual(
            snapshot.resolvedWindows(budgets: geminiOnly, names: .englishDefaults).map(\.id),
            ["antigravity-gemini-5h", "antigravity-gemini-weekly"]
        )
    }

    func testStatusLineParserMapsQuotaWindowsAndOverridesLocalBudgets() throws {
        let updatedAt = try XCTUnwrap(AntigravityStatusLineParser.parseISO8601("2026-11-29T14:00:00Z"))
        let payload = Data(#"""
        {
          "plan_tier": "Pro",
          "agent_state": "running",
          "model": {
            "id": "gemini-4-carbon-medium",
            "display_name": "Gemini 4 Carbon (Medium)"
          },
          "context_window": {
            "total_input_tokens": 45000,
            "total_output_tokens": 5000,
            "context_window_size": 1000000,
            "used_percentage": 5.0
          },
          "cost": {
            "total_usd": 0.42
          },
          "quota": {
            "claude-5h": {
              "remaining_fraction": 0.75,
              "reset_in_seconds": 3600
            },
            "gemini-weekly": {
              "remaining_fraction": 0.84,
              "reset_time": "2026-12-05T00:00:00Z"
            },
            "gemini-5h": {
              "remaining_fraction": 0.62,
              "reset_in_seconds": 7200
            }
          }
        }
        """#.utf8)

        let parsed = try AntigravityStatusLineParser.parse(payload, updatedAt: updatedAt)
        XCTAssertEqual(parsed.planTier, "Pro")
        XCTAssertEqual(parsed.windows.map(\.id), [
            "antigravity-gemini-5h",
            "antigravity-gemini-weekly",
            "antigravity-claude-5h"
        ])
        XCTAssertEqual(parsed.windows[0].remainingPercent, 62)
        XCTAssertEqual(parsed.windows[1].remainingPercent, 84)
        XCTAssertEqual(parsed.windows[2].remainingPercent, 75)

        let snapshot = AntigravityTranscriptParser.aggregate(
            records: [],
            statusLine: parsed,
            hasTranscriptDirectory: true,
            now: updatedAt
        )
        XCTAssertTrue(snapshot.hasOfficialQuotaWindows)
        let resolved = snapshot.resolvedWindows(budgets: .defaultValue, names: .englishDefaults)
        XCTAssertEqual(resolved.map(\.name), [
            "Gemini 5h",
            "Gemini Weekly",
            "Chat / Claude 5h"
        ])
    }

    func testStatusLineStalenessMarksAgedQuotaSnapshotOnlyWhenWindowsExist() throws {
        let updatedAt = try XCTUnwrap(AntigravityStatusLineParser.parseISO8601("2026-11-29T12:00:00Z"))
        let payload = Data(#"""
        {
          "quota": {
            "gemini-5h": { "remaining_fraction": 0.5, "reset_in_seconds": 3600 }
          }
        }
        """#.utf8)
        let status = try AntigravityStatusLineParser.parse(payload, updatedAt: updatedAt)
        let snapshot = AntigravityTranscriptParser.aggregate(
            records: [],
            statusLine: status,
            hasTranscriptDirectory: false,
            now: updatedAt.addingTimeInterval(45 * 60)
        )

        XCTAssertTrue(snapshot.isStatusLineStale(at: updatedAt.addingTimeInterval(45 * 60)))
        XCTAssertFalse(snapshot.isStatusLineStale(at: updatedAt.addingTimeInterval(10 * 60)))
    }

    func testUsageReaderLoadsBrainTranscriptsAndStatusLineFromTempDirectory() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("halftank-agy-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let brainDir = tempRoot.appendingPathComponent("brain", isDirectory: true)
        let convLogs = brainDir
            .appendingPathComponent("conv-1", isDirectory: true)
            .appendingPathComponent(".system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: convLogs, withIntermediateDirectories: true)

        let transcript = convLogs.appendingPathComponent("transcript.jsonl")
        try Data(#"{"type":"PLANNER_RESPONSE","created_at":"2026-11-29T14:00:00Z","model":"gemini-4-carbon-medium","input_tokens":2000,"cache_read_tokens":8000,"output_tokens":400}"#.utf8)
            .write(to: transcript)

        let statusFile = tempRoot.appendingPathComponent("statusline.json")
        try Data(#"{"plan_tier":"Ultra","quota":{"gemini-5h":{"remaining_fraction":0.9,"reset_in_seconds":3600}}}"#.utf8)
            .write(to: statusFile)

        let reader = AntigravityUsageReader(
            brainDirectoryURL: brainDir,
            statusLineURLs: [statusFile]
        )
        let now = try XCTUnwrap(AntigravityStatusLineParser.parseISO8601("2026-11-29T14:05:00Z"))
        let first = await reader.readSnapshot(now: now)
        let second = await reader.readSnapshot(now: now)

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasTranscriptDirectory)
        XCTAssertEqual(first.periods.lifetime.totalTokens, 10_400)
        XCTAssertEqual(first.statusLine?.planTier, "Ultra")
        XCTAssertEqual(first.windows.first?.remainingPercent, 90)
    }
}
