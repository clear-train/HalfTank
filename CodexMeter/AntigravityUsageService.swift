import Combine
import Foundation

/// Exposes local Antigravity conversation telemetry and optional `agy` CLI
/// `statusLine` quota snapshots through the shared `UsageSource` interface.
@MainActor
final class AntigravityUsageService: ObservableObject, UsageSource {
    @Published private(set) var windows: [UsageWindow] = []
    @Published private(set) var telemetry: AntigravityTelemetrySnapshot?
    @Published private(set) var planType: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isRefreshInFlight = false
    @Published private(set) var isStale = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var tokenUsage: TokenUsageSnapshot?
    @Published private(set) var isTokenUsageUnavailable = false
    @Published private(set) var tokenUsageErrorMessage: String?

    /// Antigravity has no banked reset credits.
    let rateLimitResetCredits: CodexRateLimitResetCreditsSummary? = nil
    let supportsTokenActivity = true
    let pushNotificationService: PushNotificationService

    private let settings: AppSettings
    private let history: UsageHistoryModel
    private let notificationManager: NotificationManager
    private let reader: AntigravityUsageReader
    private var refreshTimer: Timer?
    private var isHistoryViewActive = false
    private var pendingHistoryActivation: (key: String, resetExisting: Bool, claimLegacyHistory: Bool)?
    private var isPopoverVisible = false
    private var refreshSchedule = CodexRefreshSchedule()
    private var isFetching = false
    private(set) var historyAccountKey: String?
    private var lastHistorySnapshot: [UsageWindow]?
    private var lastHistoryAccountKey: String?
    private var lastHistoryRecordAt: Date?

    init(
        settings: AppSettings,
        history: UsageHistoryModel,
        reader: AntigravityUsageReader = AntigravityUsageReader(),
        notificationManager: NotificationManager? = nil,
        pushNotificationService: PushNotificationService? = nil,
        autostart: Bool = true
    ) {
        self.settings = settings
        self.history = history
        self.reader = reader
        self.notificationManager = notificationManager ?? NotificationManager()
        self.pushNotificationService = pushNotificationService ?? PushNotificationService(settings: settings)
        let key = UsageProvider.antigravity.historyAccountKey(for: nil)
        self.historyAccountKey = key
        self.pendingHistoryActivation = (key, false, false)

        Task { @MainActor [weak self] in
            guard let self, autostart else { return }
            self.installRefreshTimer()
            self.start()
        }
    }

    var antigravityTelemetry: AntigravityTelemetrySnapshot? { telemetry }

    /// Only show the Quota History chart when CLI `statusLine` quota windows exist;
    /// transcript-only mode charts daily tokens in Token Activity instead.
    var supportsQuotaHistory: Bool { !windows.isEmpty }

    var mostConstrainedRemainingPercent: Int? {
        mostConstrainedWindow?.remainingPercent
    }

    var mostConstrainedWindow: UsageWindow? {
        windows.min { $0.remainingPercent < $1.remainingPercent }
    }

    var menuBarTitle: String {
        guard let remaining = mostConstrainedRemainingPercent else {
            return menuBarFallbackTitle ?? (isLoading ? "…" : "--")
        }
        return "\(remaining)%"
    }

    /// Without CLI quota percentages, show today's compact token consumption in the
    /// menu bar and switcher so desktop/IDE sessions still report live activity.
    var menuBarFallbackTitle: String? {
        guard windows.isEmpty, let telemetry else { return nil }
        let todayTokens = telemetry.periods.today.totalTokens
        let formatted = CompactTokenFormatter.string(todayTokens, locale: L10n.locale)
        return L10n.format("provider.antigravity.menubar_tokens_format", formatted)
    }

    var accountDescription: String {
        guard let telemetry else { return L10n.string("account.checking") }
        if let tier = telemetry.statusLine?.planTier, !tier.isEmpty {
            return L10n.format("account.antigravity_plan_format", tier)
        }
        if telemetry.conversationCount > 0 {
            return L10n.format("account.antigravity_conversations_format", telemetry.conversationCount)
        }
        return L10n.string("account.antigravity")
    }

    var statusLineSnapshotPath: String {
        AntigravityUsageReader.primaryStatusLineURL().path
    }

    // MARK: - Provider activation

    func activate() {
        installRefreshTimer()
        start()
    }

    func deactivate() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        isPopoverVisible = false
    }

    func setHistoryViewActive(_ active: Bool) {
        guard isHistoryViewActive != active else { return }
        isHistoryViewActive = active
        if active {
            guard let pending = pendingHistoryActivation else { return }
            history.activateAccount(
                pending.key,
                resetExisting: pending.resetExisting,
                claimLegacyHistory: pending.claimLegacyHistory
            )
        } else {
            pendingHistoryActivation = pendingHistoryActivation
                ?? historyAccountKey.map { (key: $0, resetExisting: false, claimLegacyHistory: false) }
            history.deactivateAccount()
        }
    }

    func start() {
        if telemetry == nil {
            isLoading = true
        }
        refresh()
    }

    /// Recomputes remaining-quota windows immediately when the user edits local
    /// token budgets in Settings without waiting for the next background poll.
    func applyBudgets(_ budgets: AntigravityQuotaBudgets) {
        guard let telemetry else { return }
        let updated = telemetry.resolvedWindows(budgets: budgets, names: localizedWindowNames())
        if windows != updated {
            windows = updated
        }
    }

    private func localizedWindowNames() -> AntigravityWindowNames {
        AntigravityWindowNames(
            geminiFiveHour: L10n.string("provider.antigravity.window.gemini_5h"),
            geminiWeekly: L10n.string("provider.antigravity.window.gemini_weekly"),
            chatFiveHour: L10n.string("provider.antigravity.window.chat_5h"),
            chatWeekly: L10n.string("provider.antigravity.window.chat_weekly")
        )
    }

    func refresh() {
        guard !isFetching else { return }
        isFetching = true
        isRefreshInFlight = true
        if telemetry == nil { isLoading = true }

        let reader = self.reader
        Task { [weak self] in
            let now = Date()
            let snapshot = await reader.readSnapshot(now: now, localCalendar: .autoupdatingCurrent)
            await MainActor.run {
                guard let self else { return }
                self.isFetching = false
                self.apply(snapshot, at: now)
            }
        }
    }

    func refreshIfNeeded(maxAge: TimeInterval = 10) {
        guard !isFetching else { return }
        guard let lastUpdated else {
            refresh()
            return
        }
        if Date().timeIntervalSince(lastUpdated) >= maxAge {
            refresh()
        }
    }

    func setPopoverVisible(_ visible: Bool) {
        guard isPopoverVisible != visible else { return }
        isPopoverVisible = visible
        installRefreshTimer()
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        guard enabled else {
            settings.notificationsEnabled = false
            if settings.settingsDestination == .notifications {
                settings.clearSettingsError()
            }
            return
        }

        notificationManager.requestAuthorization { [weak self] granted, error in
            guard let self else { return }
            self.settings.notificationsEnabled = granted
            if granted {
                self.settings.clearSettingsError()
                self.notificationManager.evaluate(
                    windows: self.windows,
                    threshold: self.settings.notificationThreshold
                )
            } else {
                let message = error ?? L10n.string("settings.notification_denied")
                self.settings.showSettingsError(message, destination: .notifications)
            }
        }
    }

    private func apply(_ snapshot: AntigravityTelemetrySnapshot, at updatedAt: Date) {
        telemetry = snapshot
        let parsedWindows = snapshot.resolvedWindows(
            budgets: settings.antigravityBudgets,
            names: localizedWindowNames()
        )
        if windows != parsedWindows {
            windows = parsedWindows
        }
        planType = snapshot.statusLine?.planTier ?? "Antigravity"

        let accountKey = UsageProvider.antigravity.historyAccountKey(for: nil)
        if historyAccountKey != accountKey {
            historyAccountKey = accountKey
            pendingHistoryActivation = (accountKey, false, false)
            if isHistoryViewActive {
                history.activateAccount(accountKey, resetExisting: false, claimLegacyHistory: false)
            }
        }

        let staleStatusLine = snapshot.isStatusLineStale(at: updatedAt)
        isLoading = false
        isRefreshInFlight = false
        isStale = staleStatusLine
        lastUpdated = updatedAt
        errorMessage = nil
        isTokenUsageUnavailable = false
        tokenUsageErrorMessage = nil
        refreshSchedule.succeeded()

        // Compare token content without fetchedAt so idle refreshes never rewrite SQLite.
        let newTokens = snapshot.tokenUsage
        if tokenUsage?.dailyBuckets != newTokens.dailyBuckets
            || tokenUsage?.summary != newTokens.summary {
            tokenUsage = newTokens
            history.recordTokenUsage(
                newTokens,
                retention: settings.historyRetention,
                accountKey: accountKey
            )
        }

        if !parsedWindows.isEmpty,
           !staleStatusLine,
           shouldRecordQuotaHistory(parsedWindows, accountKey: accountKey, at: updatedAt) {
            lastHistoryAccountKey = accountKey
            lastHistorySnapshot = parsedWindows
            lastHistoryRecordAt = updatedAt
            history.recordQuota(
                windows: parsedWindows,
                at: updatedAt,
                isStale: false,
                source: .refresh,
                retention: settings.historyRetention,
                accountKey: accountKey
            )
        }

        if !parsedWindows.isEmpty, !staleStatusLine {
            if settings.notificationsEnabled {
                notificationManager.evaluate(
                    windows: parsedWindows,
                    threshold: settings.notificationThreshold
                )
            }
            pushNotificationService.evaluate(windows: parsedWindows)
        }
    }

    private func shouldRecordQuotaHistory(
        _ current: [UsageWindow],
        accountKey: String,
        at date: Date
    ) -> Bool {
        guard lastHistoryAccountKey == accountKey,
              let previous = lastHistorySnapshot,
              let lastHistoryRecordAt else { return true }
        if date.timeIntervalSince(lastHistoryRecordAt) >= 15 * 60 { return true }
        guard previous.count == current.count else { return true }
        let previousByID = Dictionary(
            previous.map { ($0.historyID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for window in current {
            guard let old = previousByID[window.historyID] else { return true }
            if old.usedPercent != window.usedPercent || old.resetsAt != window.resetsAt {
                return true
            }
        }
        return false
    }

    private func installRefreshTimer() {
        refreshTimer?.invalidate()
        let interval = isPopoverVisible
            ? CodexRefreshSchedule.foregroundQuotaInterval
            : CodexRefreshSchedule.backgroundQuotaInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.refreshSchedule.mayPoll(at: Date()) else { return }
                self.refresh()
            }
        }
        timer.tolerance = isPopoverVisible ? 1 : 5
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    deinit {
        refreshTimer?.invalidate()
    }
}
