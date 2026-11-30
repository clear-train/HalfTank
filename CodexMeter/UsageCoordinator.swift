import Combine
import Foundation

/// Presents the quota accounts the app is watching.
///
/// Every account keeps polling in the background so the switcher is instant and
/// history stays continuous. Only the account on screen owns the visible history
/// partition; the rest keep recording under their own account key.
@MainActor
final class UsageCoordinator: ObservableObject {
    let openCodeGo: OpenCodeGoUsageService
    let antigravity: AntigravityUsageService
    /// Prepaid balance sources; money-only unless the user configured a budget.
    private var balanceServices: [BalanceSource: BalanceUsageService]
    /// Opt-in community reset estimate; it refreshes only when the popover opens
    /// or the user asks for a refresh, never on an idle timer.
    let resetForecast = ResetForecastService()

    @Published private(set) var accounts: [StoredQuotaAccount]
    @Published private(set) var accountID: String

    private let settings: AppSettings
    private let history: UsageHistoryModel
    private var codexServices: [String: CodexUsageService]
    private var forwarders: [String: AnyCancellable] = [:]
    private var observations: Set<AnyCancellable> = []
    private var isForecastForwarded = false
    private var hasActivated = false

    init(settings: AppSettings, history: UsageHistoryModel) {
        self.settings = settings
        self.history = history
        let stored = settings.accounts
        self.accounts = stored
        self.accountID = stored.contains(where: { $0.id == settings.usageAccountID })
            ? settings.usageAccountID
            : (stored.first?.id ?? StoredQuotaAccount.defaultCodexID)
        // Optional sources only run when the user keeps them in the account
        // list; removing one stops its polling instead of hiding a live source.
        let enabledProviders = Set(stored.map(\.provider))
        self.openCodeGo = OpenCodeGoUsageService(
            settings: settings,
            history: history,
            autostart: enabledProviders.contains(.openCodeGo)
        )
        self.antigravity = AntigravityUsageService(
            settings: settings,
            history: history,
            autostart: enabledProviders.contains(.antigravity)
        )
        var balances: [BalanceSource: BalanceUsageService] = [:]
        for source in BalanceSource.allCases
        where enabledProviders.contains(UsageProvider.balanceProvider(for: source)) {
            balances[source] = BalanceUsageService(
                source: source,
                settings: settings,
                budget: Decimal(settings.budget(for: source)),
                autostart: true
            )
        }
        self.balanceServices = balances

        var services: [String: CodexUsageService] = [:]
        for account in stored where account.provider == .codex {
            services[account.id] = CodexUsageService(
                settings: settings,
                history: history,
                codexHomeDirectory: account.codexHomeDirectory
            )
        }
        self.codexServices = services
        self.resetForecast.setEnabled(settings.resetForecastEnabled)
        settings.$resetForecastEnabled
            .sink { [weak self] enabled in self?.resetForecast.setEnabled(enabled) }
            .store(in: &observations)
        settings.$balanceBudgets
            .sink { [weak self] budgets in
                guard let self else { return }
                for (source, service) in self.balanceServices {
                    service.setBudget(Decimal(budgets[source.budgetKey] ?? 0))
                }
            }
            .store(in: &observations)
        settings.$antigravityBudgets
            .sink { [weak self] budgets in
                self?.antigravity.applyBudgets(budgets)
            }
            .store(in: &observations)

        // Activate after StateObject construction completes on the main run loop.
        Task { @MainActor [weak self] in
            self?.activateSources()
        }
    }

    // MARK: - Accounts

    var activeAccount: StoredQuotaAccount {
        accounts.first { $0.id == accountID } ?? StoredQuotaAccount.defaultAccount()
    }

    func account(withID id: String) -> StoredQuotaAccount? {
        accounts.first { $0.id == id }
    }

    func source(for accountID: String) -> (any UsageSource)? {
        guard let account = account(withID: accountID) else { return nil }
        switch account.provider {
        case .codex: return codexServices[accountID]
        case .openCodeGo: return openCodeGo
        case .antigravity: return antigravity
        default:
            guard let source = account.provider.balanceSource else { return nil }
            return balanceServices[source]
        }
    }

    var activeSource: any UsageSource {
        source(for: accountID) ?? openCodeGo
    }

    func remainingPercent(for accountID: String) -> Int? {
        source(for: accountID)?.mostConstrainedRemainingPercent
    }

    func attentionLevel(for accountID: String) -> QuotaAttentionLevel? {
        source(for: accountID)?.mostConstrainedWindow?.attentionLevel(at: Date())
    }

    func windows(for accountID: String) -> [UsageWindow] {
        source(for: accountID)?.windows ?? []
    }

    func select(_ newAccountID: String) {
        guard newAccountID != accountID, account(withID: newAccountID) != nil else { return }
        accountID = newAccountID
        settings.usageAccountID = newAccountID
        applyHistoryViewOwnership()
        // The other account may not have polled since the popover opened.
        activeSource.refreshIfNeeded(maxAge: 10)
        // Hold both rules in one place: switching away from Codex hides the
        // estimate, and switching back may fetch it again once the hour is up.
        if showsResetForecast {
            resetForecast.noteActivity()
        }
    }

    /// Adds another Codex login by pointing at its own `CODEX_HOME` directory.
    @discardableResult
    func addCodexAccount(homeDirectory: URL, displayName: String) -> StoredQuotaAccount? {
        let normalizedHome = homeDirectory.standardizedFileURL
        if let existing = accounts.first(where: {
            $0.provider == .codex && $0.codexHomeDirectory?.path == normalizedHome.path
        }) {
            return existing
        }
        guard normalizedHome.path != StoredQuotaAccount.defaultCodexHomeDirectory().path else {
            return accounts.first { $0.id == StoredQuotaAccount.defaultCodexID }
        }

        let account = StoredQuotaAccount(
            id: "codex-" + UUID().uuidString,
            provider: .codex,
            displayName: displayName,
            codexHomeDirectoryPath: normalizedHome.path
        )
        var updated = accounts
        updated.insert(account, at: max(accounts.count - 1, 0))
        accounts = AppSettings.normalizedAccounts(updated)
        settings.accounts = accounts
        codexServices[account.id] = CodexUsageService(
            settings: settings,
            history: history,
            codexHomeDirectory: normalizedHome
        )
        bindForwarding()
        applyHistoryViewOwnership()
        return account
    }

    /// Adds one of the optional sources back after the user removed it. The
    /// service already exists, so this only restores the account row, its
    /// refresh timer, and its forwarding.
    @discardableResult
    func addProvider(_ provider: UsageProvider) -> StoredQuotaAccount? {
        if let existing = accounts.first(where: { $0.provider == provider && provider != .codex }) {
            return existing
        }
        let account: StoredQuotaAccount
        switch provider {
        case .openCodeGo:
            account = .openCodeGoAccount()
        case .antigravity:
            account = .antigravityAccount()
        case .codex:
            return nil
        default:
            guard let source = provider.balanceSource else { return nil }
            // A source removed at launch has no live service, so create one on
            // demand instead of leaving a dead tab behind.
            let service = balanceServices[source] ?? BalanceUsageService(
                source: source,
                settings: settings,
                budget: Decimal(settings.budget(for: source)),
                autostart: false
            )
            balanceServices[source] = service
            service.activate()
            account = .balanceAccount(for: source)
        }
        var updated = accounts
        updated.append(account)
        accounts = AppSettings.normalizedAccounts(updated)
        settings.accounts = accounts
        source(for: account.id)?.activate()
        bindForwarding()
        applyHistoryViewOwnership()
        return account
    }

    func removeAccount(id: String) {
        guard let account = account(withID: id), account.isRemovable else { return }
        switch account.provider {
        case .codex:
            codexServices[id]?.deactivate()
            codexServices.removeValue(forKey: id)
        case .openCodeGo:
            openCodeGo.deactivate()
        case .antigravity:
            antigravity.deactivate()
        default:
            if let source = account.provider.balanceSource {
                balanceServices[source]?.deactivate()
            }
        }
        forwarders[id] = nil
        accounts.removeAll { $0.id == id }
        settings.accounts = accounts
        if accountID == id {
            accountID = accounts.first?.id ?? StoredQuotaAccount.defaultCodexID
            settings.usageAccountID = accountID
        }
        applyHistoryViewOwnership()
    }

    func renameAccount(id: String, displayName: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        accounts[index].displayName = trimmed
        settings.accounts = accounts
    }

    // MARK: - Lifecycle

    private func activateSources() {
        guard !hasActivated else { return }
        hasActivated = true
        openCodeGo.updateChannel(settings.openCodeGoChannel)
        // Every service autostarts; the coordinator only decides who owns the
        // visible history partition.
        applyHistoryViewOwnership()
        bindForwarding()
    }

    /// Exactly one source may own the visible history partition; deactivating
    /// the outgoing one first keeps the store from briefly mixing partitions.
    private func applyHistoryViewOwnership() {
        for account in accounts {
            source(for: account.id)?.setHistoryViewActive(account.id == accountID)
        }
    }

    /// SwiftUI observes the coordinator only, so relay changes from every
    /// account: background accounts still update their switcher percentage.
    private func bindForwarding() {
        for account in accounts {
            guard forwarders[account.id] == nil, let source = source(for: account.id) else { continue }
            forwarders[account.id] = source.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        }
        if !isForecastForwarded {
            isForecastForwarded = true
            resetForecast.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
            }.store(in: &observations)
        }
    }

    // MARK: - Forwarded surface

    var supportsTokenActivity: Bool { activeSource.supportsTokenActivity }

    var windows: [UsageWindow] { activeSource.windows }
    var planType: String? { activeSource.planType }
    var isLoading: Bool { activeSource.isLoading }
    var isRefreshInFlight: Bool { activeSource.isRefreshInFlight }
    var isStale: Bool { activeSource.isStale }
    var errorMessage: String? { activeSource.errorMessage }
    var lastUpdated: Date? { activeSource.lastUpdated }
    var tokenUsage: TokenUsageSnapshot? { activeSource.tokenUsage }
    var isTokenUsageUnavailable: Bool { activeSource.isTokenUsageUnavailable }
    var tokenUsageErrorMessage: String? { activeSource.tokenUsageErrorMessage }
    var rateLimitResetCredits: CodexRateLimitResetCreditsSummary? { activeSource.rateLimitResetCredits }
    var historyAccountKey: String? { activeSource.historyAccountKey }
    var mostConstrainedRemainingPercent: Int? { activeSource.mostConstrainedRemainingPercent }
    var mostConstrainedWindow: UsageWindow? { activeSource.mostConstrainedWindow }
    var menuBarTitle: String { activeSource.menuBarTitle }
    var accountDescription: String { activeSource.accountDescription }
    var pushNotificationService: PushNotificationService { activeSource.pushNotificationService }
    var balanceSnapshot: BalanceSnapshot? { activeSource.balanceSnapshot }
    var antigravityTelemetry: AntigravityTelemetrySnapshot? { activeSource.antigravityTelemetry }

    /// The live money-only service behind an account, when it has one; the
    /// settings pane uses it to save keys and budgets per source.
    func balanceService(for accountID: String) -> (any BalanceSourceService)? {
        guard let account = account(withID: accountID),
              let source = account.provider.balanceSource else { return nil }
        return balanceServices[source]
    }

    var activeBalanceService: (any BalanceSourceService)? {
        balanceService(for: accountID)
    }

    func balanceAccount(for source: BalanceSource) -> StoredQuotaAccount? {
        accounts.first { $0.provider == UsageProvider.balanceProvider(for: source) }
    }

    /// Configured money-only sources, in the fixed display order.
    var configuredBalanceServices: [any BalanceSourceService] {
        BalanceSource.allCases.compactMap { source in
            guard balanceAccount(for: source) != nil else { return nil }
            return balanceServices[source]
        }
    }
    var supportsQuotaHistory: Bool { activeSource.supportsQuotaHistory }
    var menuBarFallbackTitle: String? { activeSource.menuBarFallbackTitle }

    /// The ring needs a percentage; a money-only provider draws text instead.
    var showsMenuBarProgress: Bool { mostConstrainedRemainingPercent != nil }

    /// Used by the switcher and the menu bar to label accounts that report money
    /// instead of a percentage.
    func fallbackTitle(for accountID: String) -> String? {
        source(for: accountID)?.menuBarFallbackTitle
    }

    /// The ring window the menu bar should draw for the account it shows.
    func menuBarWindow(for accountID: String) -> UsageWindow? {
        settings.popoverContent.selectedMenuBarWindow(
            from: windows(for: accountID),
            account: accountID
        )
    }

    /// Caption drawn under the menu bar percentage. The shipped caption is the
    /// Codex brand, so the default follows the account; a caption the user typed
    /// in Developer Options always wins.
    var menuBarCaption: String {
        let configured = settings.developerAppearance.captionText
        guard configured == MenuBarAppearance.defaultCaptionText else { return configured }
        return activeAccount.displayName
    }

    /// The community tracker estimates Codex quota resets, so the section and its
    /// requests belong to Codex accounts only.
    var showsResetForecast: Bool {
        activeAccount.provider == .codex
    }

    func refresh() {
        activeSource.refresh()
        if showsResetForecast {
            resetForecast.noteActivity()
        }
    }

    func refreshIfNeeded(maxAge: TimeInterval = 10) {
        activeSource.refreshIfNeeded(maxAge: maxAge)
    }

    func setPopoverVisible(_ visible: Bool) {
        for account in accounts {
            source(for: account.id)?.setPopoverVisible(visible)
        }
        if visible, showsResetForecast {
            resetForecast.noteActivity()
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        for account in accounts {
            source(for: account.id)?.setNotificationsEnabled(enabled)
        }
    }
}
