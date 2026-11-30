# HalfTank Development Guide

## Project scope

HalfTank is a native macOS menu bar app built with SwiftUI. It displays the
remaining Codex account quota without requiring the user to open Codex.

- Support macOS 13 or later.
- Keep the app menu-bar-only; do not add a normal window or Dock icon unless the
  product direction changes.
- Prefer Apple frameworks. Sparkle is the deliberate exception used for signed
  in-app updates without requiring an Apple Developer account.
- Make focused changes and preserve the existing architecture.

## Version baseline

- Version 1.0 (build 1) was CodexMeter's first accepted usable release
  baseline; its last release was 1.7.0 (build 25). HalfTank restarts the version
  line at 2.0.0 (build 1) because the bundle identity and data directory changed,
  so it is a new product rather than an in-place update.
- Keep source comments in English and reserve them for non-obvious architecture,
  protocol, state, permission, and calculation behavior. Do not narrate obvious
  Swift syntax line by line.
- Keep `README.md` synchronized with public features, build requirements,
  privacy behavior, known limitations, and the experimental App Server caveat.
- The accepted menu bar baseline uses a compact 18-point dual-ring indicator
  with visually prominent strokes: outer quota at 3 points and inner time at
  2 points. Use the brighter blue appearance choice for the default time color
  so the thinner inner ring remains legible.
- The accepted application icon is a deep navy squircle holding a silver ring
  whose lower half is filled with a mint-to-blue liquid, read as a half-full
  tank. It is rendered from `Scripts/generate_app_icon.py`, which owns the
  geometry and writes every slot in `Assets.xcassets/AppIcon.appiconset`;
  edit the script rather than the PNGs so the sizes stay consistent. Keep the
  shape simple and legible at the 16-point macOS size.

## AGENTS.md maintenance

Treat this file as living project documentation. After completing every task,
review it and update it automatically when the implementation or project state
has changed.

- Mark completed roadmap items as done and add newly agreed follow-up work.
- Keep architecture, product rules, supported systems, privacy boundaries, and
  verification commands synchronized with the codebase.
- Remove or revise instructions that are no longer accurate.
- Record durable project decisions, not temporary debugging details or
  one-off conversational context.
- Keep edits concise. If a task does not change any documented fact or roadmap
  status, do not make a cosmetic `AGENTS.md` edit merely to touch the file.

## Architecture

- `CodexMeterApp.swift` owns the `MenuBarExtra` and shared usage service, and
  terminates any earlier running `com.github.cleartrain.HalfTank` process on
  startup (`LSMultipleInstancesProhibited` is also set in `Info.plist`) so two
  menu bar icons never coexist.
- `ContentView.swift` renders quota details and user actions.
  Its quota and time progress bars use the same configurable status and time
  colors as the menu bar indicator. The popover also presents compact weekly
  quota history and 30-day token activity as separate, divider-separated links
  to the full Usage History window. Render optional popover sections from the
  user's stored order. Bound the popover to the visible height of its current
  display: keep the header, Settings, and Quit controls fixed while only the
  dynamic status and content area scrolls when it exceeds the available space.
  Keep those regions as true vertical siblings and clip the middle scroll view
  so translucent fixed controls never reveal content rendered underneath them.
  On macOS 15+, hide popover scroll indicators on opening until the first user
  scroll, then restore automatic native visibility and fade-out for that opening;
  older systems retain native behavior.
  Reserve a 12-point trailing gutter for the popover scroller by extending only
  the scroll viewport into the outer padding; keep content aligned with the header.
- `MenuBarProgressView.swift` draws the selected ring, bar, percentage, and
  caption style into an original-color `NSImage`. Keep the status-item label
  free of nested dynamic layout containers. Omit time indicators when reset
  timing is missing.
  When fresh quota decreases within the same account and selected window, hold
  only changed percentage digits red for 0.5 seconds, then fade back over 2 seconds.
  Reset the comparison on context,
  style, stale-state, or preview changes; use a cancellable bounded fade and keep
  the percent sign unchanged. With Reduce Motion, restore the color without fading.
- `CodexUsageService.swift` launches the installed `codex app-server` process
  over stdio, communicates with it using newline-delimited JSON-RPC, and owns
  refresh/freshness state. Build a deterministic child-process `PATH` from the
  selected Codex executable directory plus common local package locations so
  npm-installed launchers can find Node without invoking a login shell. Always
  discover Codex installed under NVM version directories as well as the stable
  local, Homebrew, and npm-global locations. Prefer stable direct locations
  before selecting the newest executable NVM installation. Always drain both
  stdout and stderr, retain only a bounded in-memory diagnostic tail,
  detach file-handle callbacks at EOF or process termination, and close retained
  handles during teardown so pipe readiness cannot create a CPU spin loop.
  Bound stdout reads to 64 KiB and each JSON-RPC line to 1 MiB with main-queue
  backpressure; stop the child and mark the retained snapshot stale on overflow.
  Reset framing state at teardown and ignore output from replaced processes.
  Read stderr in at most 8 KiB chunks without an unbounded termination read.
  Set `F_SETNOSIGPIPE` on the child's stdin so writing after it exits fails
  with EPIPE instead of terminating the app.
  Display only locally authored errors selected by protocol code, never raw
  App Server error messages/data or system exception descriptions.
- `Core/QuotaModels.swift` contains pure quota, remaining-time, and consumption-
  pace calculations shared with the Swift Package unit tests. `UsageWindow` is
  the provider-neutral quota window; do not reintroduce provider-specific window
  types into views, history, or charts.
- `Core/UsageProvider.swift` names every quota source and owns its stable
  history namespace, so one SQLite file can hold several providers without
  collisions.
- `Core/OpenCodeGoModels.swift`, `Core/OpenCodeGoCredentialStore.swift`, and
  `Core/OpenCodeGoClient.swift` implement the OpenCode Go source: payload
  parsing for both transports, read-only credential discovery, and the CLI/direct
  request pair with automatic fallback. Keep both transports working: the CLI
  owns token refresh, and the direct transport must never refresh a token itself
  because that would rotate the credential OpenCode is still using.
  The monthly meter reports only a reset instant, so
  `OpenCodeGoWindowMapper.durationMins` infers its cycle length as one calendar
  month back from that instant; the inferred length feeds the remaining-time bar
  and pace hints but is flagged `isDurationDerived` so `historyID` stays the
  provider-owned identifier instead of a duration bucket that would change with
  every 28- to 31-day month.
- The prepaid sources (DeepSeek, OpenRouter, Moonshot, SiliconFlow) share one
  layer: `Core/BalanceSource.swift` is the descriptor (endpoint, environment
  variable, keychain suffix, fallback currency), `Core/BalanceModels.swift`
  parses each payload into a `BalanceSnapshot` and turns it into a `UsageWindow`
  only when the user sets a budget, `Core/BalanceClient.swift` performs the single
  authenticated `GET`, and `Core/BalanceKeyStore.swift` resolves the key
  (environment first, login keychain second). `BalanceUsageService.swift` is the
  generic `UsageSource` behind all four, and `Core/DeepSeekBalanceModels.swift`
  keeps only the DeepSeek payload parser. Adding a source is one `BalanceSource`
  case, one parser branch, and one localized display name; no view changes.
  Without a budget the provider stays money-only and the menu bar draws the
  amount as text (`showsProgress == false`) rather than an empty ring. Keys are
  never written to preferences, and no request is attempted without one.
  Credential backends are injected as closures, not a protocol, because the app
  target builds with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and a protocol
  would inherit main-actor isolation.
- `UsageSource.swift` and `UsageCoordinator.swift` keep the UI account-neutral.
  Views observe the coordinator, which forwards to the source the popover is
  showing. Optional sources are only started when their account row exists, so
  removing one really stops its requests. Every account keeps its own refresh
  timer and keeps recording history under its own account key; only the shown account calls
  `history.activateAccount` (see `setHistoryViewActive`), because the history
  model exposes a single visible partition. Add a provider by conforming to
  `UsageSource` and adding a case, not by editing views.
- `Core/QuotaAccount.swift` describes a watched account: a provider, a display
  name, and for Codex the `CODEX_HOME` folder that holds its `auth.json`. Several
  Codex accounts coexist because each one is a separate home directory and thus
  a separate `codex app-server` child with its own credentials. The default
  `~/.codex` account is not removable so the app always has one source. Every
  balance source, OpenCode Go, and Antigravity is optional: removing one hides its tab,
  stops its polling, and keeps it removed across launches, and Settings lists the
  missing ones under *Add a source…* so it can be restored without editing
  preferences. Removing a balance source keeps its stored API key, so re-adding
  it resumes at once. When `~/.gemini/antigravity/brain` exists on disk,
  `AppSettings` auto-adds Antigravity once (`usage.accounts.discoveredAntigravity`)
  so existing installations surface it immediately without overriding a later
  removal. `StoredQuotaAccount.normalized` keeps the default Codex
  account first, OpenCode Go and Antigravity last, and the balance sources between them in
  `BalanceSource` order; it never re-adds a provider the user
  turned off, and drops duplicate identifiers, because one identifier owns
  one live service and one history partition. A Codex home without `auth.json`
  must report a sign-in message instead of spawning a child that would exit
  immediately on every retry.
- `AppSettings` persists the account list (`usage.accounts`) and the account shown
  first (`usage.accountID`), migrating the earlier single `usage.provider`
  preference. `UsageProvider` decoding accepts the canonical raw value plus the
  namespace and lowercase spellings so saved preferences never fail to decode.
- `Core/PopoverContentConfiguration.swift` stores the menu bar ring window per
  account (`menuBarQuotaWindowIDs`, keyed by account identifier) and still
  decodes both the pre-provider single `menuBarQuotaWindowID` and the earlier
  provider-keyed dictionary for migration.
- `ProviderSwitcherView.swift` draws the popover's account switcher: a rounded
  glass capsule with an animated sliding highlight while three or fewer sources
  exist, collapsing to a checkmarked menu past that so labels never truncate.
  Use native Liquid Glass on macOS 26 and a material plus hairline edge earlier.
- `BalanceUsageService.swift` is the shared `UsageSource` for every prepaid
  balance: no quota history (`supportsQuotaHistory == false`), no token activity,
  no banked resets, no reset sections, and a no-op `setHistoryViewActive`. It
  polls far less often than the quota providers because a balance moves only
  when the account is charged or spent down.
- `OpenCodeGoUsageService.swift` mirrors the quota-facing surface of
  `CodexUsageService` and records quota history under the OpenCode workspace key.
  Token activity and banked resets stay unavailable for providers that do not
  supply them; never fabricate either.
- `Core/AntigravityModels.swift`, `Core/AntigravityUsageReader.swift`,
  `AntigravityUsageService.swift`, and `AntigravityUsageSection.swift` implement
  the Antigravity source. `AntigravityUsageReader` incrementally scans read-only
  local conversation transcripts under `~/.gemini/antigravity/brain` (caching
  unchanged files by modification date and size) to compute Today / 7d / 30d
  token totals, context-cache hit rates, per-model Input / Cache Read / Output
  breakdowns, and daily UTC buckets recorded into `UsageHistoryStore` under the
  `antigravity` partition. When `agy` CLI's documented `statusLine` hook writes a
  snapshot to `~/Library/Application Support/HalfTank/antigravity-statusline.json`,
  `AntigravityStatusLineParser` maps its quota windows into `UsageWindow` rings
  and marks them stale after 30 minutes without an update; otherwise,
  `AntigravityQuotaBudgets` turns rolling 5-hour and 7-day Gemini and Chat/Claude
  equivalent transcript consumption (`input + 0.1 * cacheRead + output`, with
  one-click remaining-percentage calibration via `calibratedMillions`) into four
  standard remaining-quota `UsageWindow`s (setting a pool budget to `0` hides
  that bar). Never probe undocumented Antigravity language-server RPCs or read
  Antigravity OAuth credentials.
- `Core/ResetForecastModels.swift`, `Core/ResetForecastClient.swift`,
  `ResetForecastService.swift`, and `ResetForecastSection.swift` implement the
  opt-in community reset estimate. It is the only outbound third-party request in
  the app: no idle timer, at most one anonymous `GET` per hour, triggered only by
  opening the popover or a manual refresh, and redirects are refused. The tracker
  estimates Codex quota resets, so the section and its requests are limited to
  Codex accounts (`showsResetForecast`); an OpenCode account must neither show it
  nor trigger a fetch. The UI must keep the "community estimate, not an OpenAI
  guarantee" wording in every state and hide the section when a fetch fails
  instead of showing a stale number as current. The tracker's signal names are
  opaque, so the signals row carries a question-mark help button that expands an
  inline panel explaining that the percentage is the sum of the signals and what
  each one measures. A tooltip is attached too, but tooltips are not reliably
  delivered inside a menu bar popover, so the click path is the primary one.
  Keep that explanation in every supported language.
- `Core/RateLimitResetCredits.swift` decodes optional banked-reset summaries and
  detail rows from the rate-limit response. Missing or `null` summaries mean
  unavailable information rather than a confirmed zero balance.
- `Core/ResetStrategy.swift` defines the two ways the app reads a scheduled
  refill: `bridge` keeps quota until the official reset and spends a credit only
  when a window cannot last, `maximize` treats unused quota as wasted and refills
  as soon as a window is dry. It persists in `usage.resetStrategy` and defaults
  to `bridge`.
- `Core/QuotaOutlook.swift` answers, per window, whether the current burn rate
  reaches that window's own reset: `runsOut(date)`, `lastsUntilReset`,
  `idle(since:)` when the last hour shows no consumption at all, or `unknown`
  without enough history. The popover renders one row per window from it, so the
  five-hour and weekly limits stop sharing a single blended sentence. Only
  windows a day or longer count as long (`longWindowMinimumMinutes`), because a
  five-hour window refills several times a day and a shortfall there is routine.
  It reads the estimate with `allowingPastReset: true`; the displayed history
  estimate keeps suppressing projections at or after the official reset, while
  the outlook needs the unclamped moment to compare the two.
- `Core/UsageDemandProfile.swift` learns how fast quota burns per hour of the
  week, and simulates what a banked reset would change. Quota is recorded in whole
  points, so a one-point drop is attributed to the gap since the previous change,
  not to the gap between samples — otherwise a slow drain looks six times faster
  at a ten-minute sampling interval. The profile stays flat until two weeks of
  history exist, and the burst multiplier (three, fixed) only applies inside the
  declared window. Keep `UsageSurge.hourOptions` and the reset advice read-only:
  the app never redeems a reset.
- `Core/ResetCreditAdvisor.swift` turns banked resets, the per-window outlooks,
  and the community reset estimate into the one-line voucher suggestion shown
  with the banked resets. Only long windows drive it; a credit spent to cover a
  five-hour window is waste. Keep the rule order: spend now when a long window is
  projected to run dry before its own reset (`useNow`), hold when a likely
  automatic reset is expected before the credit expires, and for `maximize` also
  refill a long window already at or below twenty percent (`useHeadroom`). Then
  spend a credit expiring inside the warning window while a long window is at or
  below fifty percent, otherwise hold. `bridge` therefore only reacts to a real
  shortfall, while `maximize` also protects headroom.
  When history is thick enough, `ResetCreditDemand` simulates the cycle instead:
  a banked reset does not add quota, it refills now and restarts the weekly clock,
  so a credit is only worth it when the account would otherwise be blocked before
  its next refill. That check outranks the heuristics above; if it never fires, the
  rules fall through unchanged.
  Every recommendation carries `windowName`, `windowPercent`, and
  `recommendedAt`, so the one-liner names the window, its remaining quota, and
  the moment it points at instead of saying "not yet". Keep the thresholds as
  default arguments (60% probability, a 48-hour expiry warning), keep the advice
  read-only so it never spends a reset, and return nothing when no usable credit
  exists.
- `Core/AppIdentity.swift` holds the product identity: display name, bundle
  identifier (`com.github.cleartrain.HalfTank`), the `HalfTank` Application
  Support directory, the Keychain service name, and the repository URL. Keep new
  user-visible or on-disk identity literals here instead of scattering them, and
  keep the `legacy*` values so the migration can still find pre-rename data.
- `Core/AppIdentityMigration.swift` performs the one-time move from CodexMeter:
  it copies `UsageHistory.sqlite` plus its `-wal`/`-shm` files into the new
  directory when that directory has no database yet, and imports missing keys
  from the `com.raycal.CodexMeter` defaults domain. Both steps are idempotent,
  never delete or overwrite the legacy data, and run in `CodexMeterApp.init()`
  before settings or history read anything. A failed copy must not block launch.
- `Core/HistoryAccountIdentity.swift`, `Core/HistoryModels.swift`,
  `Core/UsageHistoryStore.swift`, and `Core/SemanticVersion.swift` contain
  testable pseudonymous account partitioning, history, SQLite migration,
  retention, CSV, estimation, gap, and semantic-version logic.
- `UsageHistoryModel.swift` bridges the actor-backed SQLite store to the UI.
  `UsageHistoryView.swift` owns the quota and token range filters, export/clear
  actions, and the separate quota/token presentation.
  `HistoryChartComponents.swift` owns shared token chart data, compact `k/M/B`
  formatting UI, hover selection, and the macOS 26 Liquid Glass card with an
  earlier-system material fallback. Keep the full history view in an
  independent, resizable, full-screen-capable Window scene with a transparent
  integrated title bar so charts and save/confirmation panels survive menu bar
  popover focus changes. Use the native traffic-light controls instead of an
  additional in-content Close button.
- `UpdateChecker.swift` adapts Sparkle's standard updater to app state, stable
  and beta channels, manual checks, and the automatic-install preference. A build
  whose `Info.plist` has no `SUPublicEDKey` or no `SUFeedURL` cannot self-update,
  so the updater must not start at all: showing a check button or letting Sparkle
  report a signature/feed failure only produces an error the user cannot act on.
  About then points at the releases page instead.
  Sparkle owns the daily schedule, signed download, replacement, and relaunch.
  `AboutView.swift` presents version/build, update channel, automatic-install
  preference, repository, local data location, privacy, and license status.
- Developer Options can create a separately identified 30-day history fixture
  and a temporary v9.9.9 update state. These fixtures must not change live quota,
  send notifications, or survive as real release state.
- `Core/MenuBarAppearance.swift` contains bounded, codable appearance values and
  deterministic developer preview fixtures, including custom quota/time values.
  `DeveloperOptionsView.swift` provides live appearance tuning without touching
  account data. Embed it in the shared settings window because a sheet attached
  to `MenuBarExtra(.window)` disappears when the status item loses focus.
- `Core/PopoverContentConfiguration.swift` stores presentation-only popover
  visibility, ordering, per-quota-window choices, and the stable quota identity
  used by the menu bar indicator. The default layout shows the standard
  five-hour quota, standard weekly quota, Reset Opportunities, Quota History,
  and Token Activity; the GPT-Reserve weekly bucket starts hidden.
  A missing menu bar selection means automatic mode and selects the returned
  quota window with the lowest remaining percentage; an explicitly chosen
  window remains selected. Quota History separately defaults to the standard
  `codex` weekly bucket.
  `PopoverCustomizationView.swift` presents these controls and a live preview in
  the Menu Bar & Popover settings category. Hidden sections must continue
  refreshing and recording history.
- `AppSettingsView.swift` owns one resizable settings window with General,
  Menu Bar & Popover, Notifications, History & Backup, and Developer categories. The menu bar
  Settings row opens this window directly; do not expand settings inline.
  About is the final sidebar category and embeds About/update content in the
  settings detail pane. History & Backup uses the same grouped Form as General.
  Usage History also retains its separate window.
- `AppSettings.swift` persists in-app language, app appearance, menu bar,
  popover content, notification, threshold, launch-at-login, and separately
  namespaced developer preferences. App appearance defaults to following the
  system and may be overridden to Light or Dark for all app content windows;
  synchronize both SwiftUI's preferred color scheme and each content host's
  `NSWindow.appearance` because `MenuBarExtra` materials do not reliably honor
  the SwiftUI preference alone. Keep the menu bar label itself aligned with the
  system menu bar appearance.
  `NotificationManager.swift` owns local notification delivery and checks the
  existing system authorization before requesting it. `Core/QuotaAlertTracker.swift`
  decides alert transitions: key state by `historyID`, alert when a window
  enters over-pace or low-quota, clear over-pace only after recovering by 2
  points and low-quota only at threshold + 2, re-arm on a new reset cycle, and
  persist the state so relaunching within a cycle does not repeat alerts.
  `NotificationsSettingsView.swift` groups local alerts and opt-in Bark, Gotify,
  Telegram, and Discord channels with secure inputs, test actions, and delivery
  status. `PushNotificationService.swift` delivers replenishment reminders only
  for selected five-hour/weekly windows, with actual observed remaining quota,
  at most three attempts for transient failures, bounded Retry-After, and
  account/configuration cancellation. Use HTTPS, refuse redirects, and display
  locally authored errors instead of raw network/server details. Do no remote
  work while idle or disabled and do not add a new polling timer.
  `Core/PushDelivery.swift` owns request/response, retry, and deduplication policy.
  `Core/PushCredentialStore.swift` stores push secrets in the local login
  Keychain (including the Discord webhook URL); preserve legacy values until
  migration succeeds and surface failure. Backups never include push settings.
  `Core/QuotaResetTracker.swift` models quota window replenishment and full
  restoration without triggering on unused sliding timestamps or account boundaries.
- `Localizable.xcstrings` is the source of English, Simplified Chinese, and
  Traditional Chinese user-facing strings.
- Use `account/read` for account metadata and `account/rateLimits/read` for quota
  windows plus optional banked-reset availability. Refresh after
  `account/rateLimits/updated` notifications. Treat
  `account/updated` as an account boundary: clear the previous account's visible
  quota and notification state, deactivate its history partition, then re-read
  with token refresh enabled. If the existing App Server rejects or stalls that
  refresh, restart only the child App Server once and retry through normal
  initialization.

Do not scrape ChatGPT web pages, read Codex authentication files directly, or
copy access tokens into app storage. Authentication and token refresh belong to
Codex App Server.

## History and update rules

- Store successful non-stale quota changes plus an unchanged 15-minute anchor
  in `~/Library/Application Support/HalfTank/UsageHistory.sqlite`, copied over
  from `CodexMeter/` on first launch by `Core/AppIdentityMigration.swift`.
- Persist quota history under a duration-scoped bucket identity rather than the
  App Server's positional `primary`/`secondary` slot. SQLite schema v5 repairs
  both pre-v4 rows and raw IDs appended by an older process during the v4
  upgrade so a slot swap cannot hide, duplicate, or combine quota windows.
- Normalize small reset timestamp jitter and a sliding reset while quota remains
  at 100%; neither represents a real quota cycle boundary. Apply the same
  normalization when rendering older rows. Also ignore a short-lived stale reset
  date that moves backward and returns to the prior date, so transient App Server
  snapshots cannot create overlapping curves or inflate observed consumption.
- Keep quota percentage and token activity as separate metrics. Treat
  `account/usage/read` as optional and never turn its absence into a quota
  refresh failure.
- Default Quota History to the current weekly reset cycle on a fixed seven-day
  domain. Also offer rolling 7-day, 14-day, and one-month ranges plus natural
  calendar weeks and months. Keep Current cycle, Last 7 days, Last 14 days, and
  Last month in the primary selector, then expose natural-period navigation
  behind a final Browse option. Browse supports Week/Month, previous/next
  navigation, a return-to-current action, and stops at the oldest retained
  sample. Resolve natural boundaries with the user's calendar and time zone,
  and query each calendar interval lazily from SQLite. Start each visible cycle
  at 100% at its reset boundary and keep separate reset cycles as separate curve
  series rather than smoothing across the reset jump. Use the same custom
  capsule selector style for quota and token history.
- Let the full Quota History window select every quota window returned by the
  service. Use each window's returned duration for cycle starts, chart domains,
  ideal pace, and consumption totals; never force shorter windows onto a
  seven-day cycle or add different quota-window types together.
- Calculate **Observed quota consumed** from raw remaining-quota samples within
  the displayed interval, but omit this summary for **Current cycle** because
  the remaining-quota metric already communicates that single-cycle state.
  Establish 100% only at a known reset boundary, use
  the first in-range sample for a clipped leading cycle, and add each cycle's
  observed decrease so totals may exceed 100%. If the leading or trailing
  boundary is unobserved, or a gap can hide an entire cycle, label the result as
  a lower bound such as **At least 220%** instead of estimating missing use.
  Detect such gaps across the whole sample timeline, including spans between
  consecutive reset cycles. When reset timing is missing, still plot recorded
  samples and shade gaps without a synthetic 100% start or ideal-pace line, show
  Current cycle over the trailing window duration ending now, and count only
  observed decreases as a lower bound.
- Draw one monotonic smooth curve through recorded points. Keep it continuous
  across missing periods, but shade gaps longer than 30 minutes so interpolation
  cannot be mistaken for confirmed usage. Draw the actual quota trend directly
  from recorded points with the accepted thin, dense rounded-dash style at 55%
  opacity: the full chart uses a 1.25-point `[2, 4]` stroke and the compact chart
  uses a 1-point `[1, 3]` stroke. Retain the 28% full-chart and 22% compact-chart area fills.
  Apply a display-only centered five-point `[1, 4, 6, 4, 1]` weighted average to
  the dashed trend line within each reset cycle, preserving its first and last
  points. Render the gradient area from raw samples. Never write smoothed or
  fabricated intermediate samples into SQLite.
- Only show a quota-exhaustion estimate for at least three monotonic samples in
  one continuous segment spanning at least 15 minutes and changing by at least
  two percentage points. Suppress estimates at or beyond the official reset.
  Fit the rate per active minute, not per wall-clock minute: intervals that spent
  no quota add no elapsed time, so a pause cannot pass for steady use. Use
  Theil-Sen (the median of pairwise slopes) instead of least squares so one burst
  cannot define the trend, weight recent pairs with a 45-minute half-life, convert
  active minutes back to wall time with the observed active share, and cap the
  pairwise work to the newest 240 samples of a cycle. Present the median as the
  headline and add the fast/slow bounds once they differ by five minutes or more;
  when the active share is low, say that the estimate follows active usage time.
  Keep `projectedDate(reaching:)` on the estimate: it scales the fitted span by
  the share of quota still above the requested floor, which is how the reset
  advice gets a concrete moment instead of guessing one from the reset date.
- Partition quota samples, token buckets, summaries, history views, developer
  fixtures, and CSV exports by a local account key. For ChatGPT accounts, derive
  that key from normalized account type and email using SHA-256 plus a random
  installation-local salt; never persist or export the email itself. SQLite
  schema v3 assigns pre-upgrade rows to `legacy`, then lets the first identifiable
  account claim them only when that account has no existing rows. API-key and
  Bedrock responses expose no stable identifier, so reuse one anonymous key
  between launches but clear that partition on an explicit account boundary.
- Upsert token daily buckets so each account's local chart can accumulate beyond
  the endpoint's recent window. The popover shows 30 days; the full window offers
  7-day, 30-day, 90-day, one-year, and all-data views with `k/M/B` labels.
  Keep daily bars through 90 days, group one-year data weekly, and group all-time
  data monthly so long ranges remain legible.
- Show the standard `codex` weekly quota cycle as a compact, axis-free chart in
  the popover above Token Activity. If the App Server returns multiple seven-day
  buckets, do not select one by alphabetical order; retain every bucket for an
  explicit choice in the full history view. Reuse the full history chart
  component and the same fixed seven-day cycle rather than maintaining separate
  calculations.
- Keep the token Chart mark tree static during hover. Resolve the selected bar's
  temporal bucket midpoint (12 hours for a day, 3.5 days for a week, and half
  the real calendar-month duration for a month) through `ChartProxy`. Pass the
  same UTC Gregorian calendar to `BarMark` that token aggregation and midpoint
  calculation use so local time zones cannot shift the rule. Then draw
  both its rule and tooltip in `chartOverlay`. Keep the rule centered on the
  selected bar, let the tooltip
  follow the pointer in both axes, and clamp only the tooltip to the plot edges
  so the first and last bars never move. Give the selected bucket a clear
  style response without changing mark geometry, and use an opaque tooltip
  surface rather than nesting another material inside Liquid Glass.
  Build every token chart's horizontal calendar axis independently from its
  recorded bars. Keep empty day, week, or month buckets on the timeline without
  fabricating zero-token bars, then sample labels from that complete axis.
  Feed every UTC bucket start to `AxisMarks`, render text only for the sampled
  labels, and use `AxisValueLabel(centered: true)` so Swift Charts centers each
  visible date with the same temporal interval used by its `BarMark`. Include
  one unlabeled trailing boundary mark so the final visible bucket has a next
  interval and its label does not fall back to the bucket's leading edge.
  Animate hover selection without changing mark geometry: ease bar opacity and
  the centered rule over roughly 150 ms. Keep the tooltip entirely unanimated
  so its appearance, content, and pointer-following position update immediately.
  Disable the remaining transitions when Reduce Motion is enabled.
- Apply the selected 7-, 30-, 90-day, one-year, or forever retention locally;
  default new installations to forever because daily buckets are small. CSV exports
  include only the active account and contain both raw Unix timestamps and
  readable ISO 8601 local times with UTC offsets. They may contain calculated
  quota fields and token counts, but never an account key, account email,
  authentication data, or raw App Server responses.
- Use Sparkle's HTTPS appcast and EdDSA verification for every downloadable
  update. Require Sparkle 2.9.6 or later for its security fixes.
  Keep the public key in `Config/CodexMeter-Info.plist` and the private
  key only in the maintainer's login Keychain. This repository starts with an
  empty `SUPublicEDKey`, `SUEnableAutomaticChecks = false`, and an empty
  `appcast.xml` channel because the upstream signing key belongs to CodexMeter's
  maintainer; generate a new key pair with Sparkle's `generate_keys` before the
  first release. Never reuse the upstream key, and never point `SUFeedURL` back
  at the upstream repository, or a shipped build would silently replace itself
  with that project's releases. Check daily, keep stable as the
  default channel, and use `beta` only when prereleases are enabled. Automatic
  download and installation must remain an explicit user preference.
- Generate release entries with `Scripts/prepare_sparkle_update.sh`, upload the
  exact signed archive to the matching GitHub Release, and verify the appcast's
  URL and signature before publishing. Version 1.2.1 cannot self-update to
  1.3.0; the first Sparkle-enabled upgrade remains a manual DMG installation.
- For ad-hoc releases, run `Scripts/sign_ad_hoc_release.sh` on the built app
  before creating the DMG. It re-signs the stripped embedded Sparkle framework
  before signing and strictly verifying the outer app bundle.

## Quota display rules

- The API returns `usedPercent`; calculate remaining quota as
  `100 - usedPercent` and clamp it to `0...100`.
- Display every returned quota window in the popover.
- Separate quota windows, Token Activity, Settings, and the footer with dividers
  in the popover. Do not add nested card backgrounds around quota or token
  sections; the menu-bar window already provides the containing surface.
- In automatic mode, display the lowest remaining percentage across returned
  quota windows so the most constrained limit is always visible. Preserve an
  explicit quota-window selection even when another window becomes lower.
- Label the percentage as Codex remaining quota. Visual state priority is:
  below 20% is critical/red; otherwise above ideal pace is warning/yellow;
  otherwise use the normal system/accent color. Apply the same rule to the
  detail quota bar.
- In the menu bar, the outer ring represents remaining quota and follows the
  quota state color. The inner ring represents remaining time in blue. Do not
  draw the inner ring when the server does not provide enough reset timing data.
- Resolve dynamic AppKit colors against SwiftUI's current color scheme before
  passing them to native progress controls. Also key each metric
  `ProgressView` to `colorScheme` so AppKit cannot reuse a control whose tint it
  reset during a live appearance change and leave it at accent blue.
- Show a localized countdown to reset in the detail footer instead of repeating
  the used percentage.
- When `rateLimitResetCredits` is present, show its confirmed available count in
  a read-only, divider-separated popover section. Show usable detail rows with
  backend title, description, grant time, and expiration when provided. For a
  valid grant-to-expiration interval, draw a minute-updated remaining-lifetime
  progress bar that starts at 100% when granted and reaches 0% at expiration.
  Use the quota bar's configurable normal color while at least 20% remains,
  warning/yellow below 20%, and critical/red below 10%.
  Omit the bar instead of guessing when expiration or a valid interval is
  missing. Do not expose a redemption action or interpret missing data as zero.
- Use returned window durations and reset timestamps instead of hard-coding the
  account's quota structure.
- Never log account email addresses, tokens, or raw authentication responses.

## Refresh and freshness rules

- Refresh quota immediately at launch, every 10 seconds while the popover is
  visible (one-second timer tolerance), every 60 seconds while hidden (five-second
  tolerance), after an App Server rate-limit notification, and on manual request.
  Skip history-store checks for unchanged quota snapshots until the 15-minute
  anchor is due; keep meaningful reset changes and account boundaries recordable.
  Poll account metadata and optional Token Activity at most once per minute;
  explicit account changes immediately reset those schedules and usage caches.
  Automatic refresh failures back off for 20, 40, 80, 160, then 300 seconds;
  successful quota reads reset backoff. Manual and server-event refreshes may
  bypass it. Keep the existing single child-restart recovery attempt.
  Compare token content without fetchedAt before writing it; only invalidate
  quota history views when a changed sample or 15-minute anchor was inserted.
- Skip a refresh while the previous rate-limit request is still in flight.
- Time out a rate-limit request after 20 seconds. Time out `initialize` after
  20 seconds as well; an `initialize` error, timeout, or malformed response stops
  the child so the next refresh starts a new one. Every response without an
  object result must still release its in-flight state.
- On failure, retain the last successful quota snapshot and mark it as possibly
  stale instead of clearing the menu bar. The exception is an explicit
  `account/updated` notification, where showing the previous account's quota
  would be misleading.
- Recalculate remaining-time UI locally once per minute without an extra server
  request.
- Show seconds in the popover's last-updated timestamp so successful ten-second
  refreshes are visible; keep other time formatting unchanged.

## macOS settings

- `LSUIElement` must remain enabled so the app does not appear in the Dock.
- Keep the app category set to `public.app-category.utilities`.
- App Sandbox is currently disabled because the app needs to launch the user's
  locally installed Codex executable. Revisit this deliberately before any Mac
  App Store distribution work.
- Compile-only builds may disable code signing, but notification and
  `SMAppService` testing must use a signed build (Xcode's "Sign to Run Locally"
  is sufficient for local development).
- CodexMeter 1.7.0, the release HalfTank forked from, shipped with an ad-hoc
  signature and no notarization because no valid Apple signing identity was
  available at release time. Do not describe HalfTank builds as Apple
  Development or Developer ID signed unless they actually are. Replace this with
  a Developer ID and notarized workflow before claiming frictionless
  distribution.
- Sparkle's EdDSA signature authenticates update archives independently of the
  app's ad-hoc code signature. It does not notarize the app or remove Gatekeeper
  warnings.
- Keep the deployment target at macOS 13 unless a new API requires a later OS.

## Roadmap / TODO

### Confirmed next features

- [x] Add update checking against the project's GitHub Releases. Provide a
  manual **Check for Updates** action and daily checks. Use Sparkle's EdDSA-
  signed appcast for one-click download, installation, and relaunch. Ignore
  prereleases unless explicitly enabled, keep the current version usable when
  checks fail, and offer automatic download/install only as an explicit user
  preference. Keep Apple notarization as a separate future distribution step.

- [x] Add an **About HalfTank** page that shows the installed version and
  build number, GitHub repository link, update-check action, stable/prerelease
  update-channel preference, local data location, concise privacy explanation,
  and open-source license information. Keep account identity and authentication
  details out of this page.

- [x] Add a usage-history section to the details popover with two separate
  views so quota percentage and token activity are never presented as the same
  metric:
  - **Quota History**: record timestamped snapshots from
    `account/rateLimits/read` and `account/rateLimits/updated`, with separate
    series for every returned quota window;
  - **Token Activity**: request `account/usage/read` and display available daily
    token buckets plus lifetime tokens, peak daily tokens, current and longest
    streaks, and longest-running turn duration.
- [x] Plot the current weekly Quota History on a fixed seven-day horizontal
  domain and `0...100` vertical scale. Begin every new cycle at 100%, connect
  available samples with a monotonic smooth curve, shade long missing-data
  periods without breaking the curve, and retain a distinct ideal-consumption
  reference line.
- [x] Add Quota History range controls for the current reset cycle, rolling
  7-day, 14-day, and one-month views. Preserve per-cycle ideal pace lines,
  reset boundaries, and missing-data shading across longer ranges.
- [x] Treat Quota History as near-real-time rather than per-token telemetry.
  Record immediately after a successful refresh or App Server rate-limit
  update. Avoid duplicate minute-by-minute rows by recording changes plus a
  periodic 15-minute anchor. Preserve step changes because `usedPercent` is an
  integer snapshot rather than a continuous measurement.
- [x] Store chart history locally with no cloud sync. Let the user select a
  retention period of 7 days, 30 days, 90 days, or forever; show the current
  local storage size; and provide actions to export CSV and clear all local
  history. Version the storage schema and add tested forward migrations so an
  app update can preserve older history when fields or indexes change. A failed
  migration must not prevent the menu bar app from launching. Never include
  account email addresses, authentication data, or raw server responses in the
  stored or exported records.
- [x] Show explicit shaded gaps whenever the app was not running or data was
  stale. Keep the visual curve continuous for readability, but never backfill
  stored samples or imply that the shaded interpolation is confirmed usage.
  Treat a changed reset timestamp or a falling used percentage as a new cycle.
- [x] Add an optional quota-exhaustion estimate only after enough recent samples
  exist to support a meaningful trend. Label it as an estimate, show when it was
  calculated, suppress it for sparse, stale, reset-crossing, or non-monotonic
  data, and never replace the official reset time with a prediction. The rate is
  now fitted against active usage time with a recency-weighted Theil-Sen slope
  and reported as a range, because quota burns in bursts rather than evenly.
  Later work: an hour-of-week profile that projects exhaustion from the account's
  own weekly rhythm instead of a single rate.
- [x] Handle `account/usage/read` as optional account-dependent data.
  `dailyUsageBuckets` and summary fields may be absent, and API-key-only or
  Bedrock authentication may not support this endpoint. Show an unavailable
  state without treating it as a network failure or fabricating token counts.

- [x] Add an expandable Developer Options section for live menu bar appearance
  tuning. Persist experimental values separately from normal user preferences
  and provide a one-click reset to the accepted 1.0 defaults. Include controls
  for:
  - percentage font size, weight, and vertical position;
  - caption text, visibility, font size, weight, color, and vertical position;
  - overall indicator width and height;
  - ring diameter, outer and inner stroke widths, ring gap, start angle, and
    background-track opacity;
  - spacing between the indicator and text, plus horizontal padding;
  - normal, warning, critical, time-ring, and stale-indicator colors;
  - stale-indicator visibility, size, and placement.
  Clamp every numeric control to a safe rendering range so experimental values
  cannot create a zero-sized or excessively large status item.
- [x] Add multiple selectable menu bar visualization styles while keeping the
  current concentric-ring design as the default:
  - concentric quota/time rings with percentage and optional caption;
  - a horizontal progress bar beside the percentage;
  - a compact progress bar below the percentage, replacing the `Codex` caption;
  - two compact horizontal bars for remaining quota and remaining time;
  - percentage-only and progress-only minimal variants.
  Every style must retain a non-color status cue and a localized accessibility
  description. Styles that cannot show reset timing must not invent it.
- [x] Add developer-only preview data so every visual state can be tested
  without changing or waiting for the real account quota. Provide presets for
  normal, over-pace/warning, below-20-percent/critical, zero quota, stale data,
  missing reset timing, long localized text, and all supported languages. Make
  preview mode visually identifiable, keep it local, never send notifications
  from preview values, and return to live data with one action. Provide custom
  `0...100%` sliders for remaining quota and remaining time; moving either
  slider switches the preview preset to Custom.
- [x] Add a live preview area inside Developer Options and an action to copy the
  active appearance configuration as readable JSON for bug reports and future
  design comparisons. Do not include account metadata or quota snapshots in the
  exported configuration.

- [x] Replace or augment the static menu bar symbol with a compact progress
  indicator that visualizes the most constrained window's remaining quota.
  Keep the numeric percentage visible so the state is not communicated by
  shape or color alone.
- [x] Localize the complete UI into English (`en`), Simplified Chinese
  (`zh-Hans`), and Traditional Chinese (`zh-Hant`). Move user-facing strings to
  a String Catalog, remove hard-coded Chinese strings from Swift source, and
  allow language selection inside the app with a system-default option.
- [x] Expand each quota window in the popover with two directly comparable
  progress bars on the same scale and in the same direction:
  - remaining quota percentage;
  - remaining time percentage before reset.
- [x] Add a consumption-pace status for every window. Calculate it from API
  data rather than assuming fixed five-hour or seven-day products:

  ```text
  windowStart = resetsAt - windowDuration
  elapsedPercent = clamp((now - windowStart) / windowDuration * 100, 0...100)
  remainingTimePercent = 100 - elapsedPercent
  remainingQuotaPercent = clamp(100 - usedPercent, 0...100)
  paceDelta = remainingQuotaPercent - remainingTimePercent
  ```

  Treat `paceDelta >= 0` as safe/on pace because the remaining-quota bar is at
  least as long as the remaining-time bar. Treat `paceDelta < 0` as above the
  ideal consumption pace. For example, halfway through a seven-day window,
  using no more than 50% is on pace. If duration or reset data is missing, show
  the quota without guessing a pace status.
- [x] Present pace status with concise text and accessible colors. Do not rely
  on red/green alone; include a symbol or label such as "On pace" and "Over
  pace".

### Candidate follow-ups

- [x] Generalize the prepaid balance source so DeepSeek, OpenRouter, Moonshot,
  and SiliconFlow share one client, key store, and money-first view: each source
  is a descriptor plus a payload branch, keys resolve from the provider's
  environment variable and then the login keychain, and a source becomes a ring
  only after the user enters a budget. Later work: Together, Fireworks, and other
  balance or subscription endpoints, plus balance history and low-balance alerts.

- [x] Add the DeepSeek platform balance as a `UsageSource`: `GET /user/balance`
  with a key from `DEEPSEEK_API_KEY` or the login keychain, money-first display,
  an optional budget that turns the balance into a ring, menu bar percentage and
  pace hints, and a text-only menu bar when no budget is set. Later work: balance
  history, a low-balance notification, and per-line currency selection.

- [x] Add the opt-in community reset estimate: an hourly-throttled anonymous read
  of `pingreset.com/api/status`, a popover section with the probability,
  last/next expected reset and the tracker's signals, an off-by-default setting,
  and a permanent "estimate, not a guarantee" label. Later work: combine it with
  the exhaustion forecast to recommend when to spend a banked reset.

- [x] Add independent Bark, Gotify, Telegram, and Discord quota-replenishment
  notification channels; secure credentials, accurate partial recovery text,
  server-acceptance status/test messages, bounded retry, and account cancellation.

- [x] Re-investigate the **quota progress-bar tint regression after a live
  Light/Dark appearance switch**. While HalfTank remains running, switching
  the system appearance can make both five-hour and weekly quota bars fall back
  to accent blue even though their status labels remain green and the time bars
  keep the configured time color. Dynamic-color resolution alone was not
  sufficient because SwiftUI reused the same native `NSProgressIndicator` as
  AppKit reset its tint. Key the control identity to `colorScheme` so each
  appearance gets a newly tinted control while preserving all existing
  normal/warning/critical color rules.

- [x] Display available **Codex rate-limit reset opportunities** from
  `rateLimitResetCredits` in the existing `account/rateLimits/read` response.
  Show `availableCount` in the details popover and, when supplied by the
  backend, each available reset's title, description, grant time, and expiration
  time. Show a minute-updated remaining-lifetime progress bar when the backend
  provides a valid grant-to-expiration interval. Treat a `null` summary or
  missing detail rows as unavailable information, not as a confirmed zero
  balance, and distinguish banked resets from purchased credits and automatic
  quota-window resets. Refresh this state with the normal quota request,
  localize it in all supported languages, and cover nullable, count-only,
  detailed, and expired responses with tests. Keep the first version read-only;
  do not call `account/rateLimitResetCredit/consume` until a separate, explicitly
  confirmed redemption design prevents accidental use.
  `ResetCreditAdvisor` now suggests when to spend a banked reset by combining the
  active-time exhaustion estimate with the community reset probability, and the
  suggestion stays read-only too.

- [x] Add **menu-bar popover content customization** in Settings. Let users
  independently show or hide each quota window returned by Codex—including the
  weekly and five-hour limits—plus reset opportunities, compact Quota History,
  and Token Activity. Generate quota-window choices from the returned duration
  and identity instead of hard-coding only known products. Let users reorder the
  enabled sections with a clear live preview. Preserve the current layout as the
  default and provide a one-click reset to that default. Keep the app
  header/refresh action, Settings entry, freshness or error status, and Quit
  action always reachable so a user cannot hide the controls needed to restore
  the layout. Treat visibility as presentation only: hiding a quota window or
  section must not clear history, stop background collection, or change refresh
  behavior. Persist the preference locally and localize and accessibility-label
  every customization control.

- [x] Support **OpenCode Go** as a second quota source. Read the 5-hour, weekly,
  and monthly Go meters from the OpenCode the user is already signed in to,
  preferring the official `opencode api --standalone experimental.usage.limits`
  CLI call and falling back to, or optionally using, the direct
  `/zen/go/v1/usage` request built from the read-only local OpenCode credential.
  Never write OpenCode's database and never refresh its token. Reuse the same
  rings, pace hints, reset countdowns, and quota history, keep each provider's
  history in its own namespace, and hide Token Activity for providers that
  cannot supply it. Both providers now poll in parallel and the popover switches
  between them with tabs; the menu bar ring window is chosen per provider.
  Later work: per-model Go budgets, extra-usage spending, and other providers.

- [x] Support **several accounts at once**, starting with multiple Codex
  logins. Model each watched account explicitly (provider, display name, and the
  Codex `CODEX_HOME` folder), let users add a Codex account by choosing that
  folder and remove any account beyond the two provider defaults, and keep a
  separate child process, quota snapshot, menu bar ring choice, and history
  partition per account. Every account keeps polling in the background while
  only the shown one owns the visible history partition. Report a clear sign-in
  message for a Codex home that has no credentials instead of retrying a child
  process that cannot answer, and migrate the earlier single-provider
  preference. Later work: per-account notification thresholds and a sign-in
  helper that runs `codex login` for a new folder.

- [ ] Add an optional **System Monitor** module, starting with real-time network
  throughput in the menu bar. Show separate upload and download rates with
  automatically scaled `B/s`, `KB/s`, `MB/s`, and `GB/s` units, plus selectable
  compact display styles and a more detailed popover view. Read only local
  interface byte counters at a low-overhead interval; do not capture packets,
  destinations, domains, or traffic contents. Define how Wi-Fi, Ethernet, VPN,
  virtual adapters, interface switching, sleep/wake, and counter resets are
  handled before implementation. Keep this module optional and architecturally
  separate from Codex quota/history so it can be disabled without affecting
  refresh, notifications, or account data. Evaluate CPU, memory, temperature,
  and similar system indicators later as separate modules rather than bundling
  them into the first network-speed release.

- [x] Add a lossless **HalfTank Backup** export and restore workflow for
  moving all local history to another Mac. Use a versioned
  `.codexmeterbackup` archive rather than treating CSV as a database backup.
  Create a transactionally consistent SQLite snapshot with the SQLite backup
  API so live WAL/SHM state cannot be missed, and include a small manifest with
  backup format version, database schema version, creation time, app version,
  integrity checksum, and the installation history-identity salt required to
  preserve every opaque account partition on the destination Mac. Include all
  quota windows, quota samples, token daily buckets, token summaries, and
  retention-independent history, but never include Codex authentication,
  access tokens, account email addresses, raw App Server responses, or unrelated
  app preferences. Treat restore as an explicit full replacement for the first
  version: validate the archive and reject unsupported newer schemas, create an
  automatic recoverable backup of the destination's existing history and salt,
  stop database writes, atomically replace and reopen the store, restore the
  identity salt before account activation, then verify row counts/checksums and
  refresh or relaunch the app. Clearly warn that existing local history will be
  replaced, never silently merge, and add tests for WAL-consistent backup,
  corrupted archives, schema compatibility, rollback after failed restore,
  multi-account isolation, and successful migration to a fresh Mac. Keep CSV
  export as a separate human-readable feature; CSV import is not required for
  this lossless restore workflow.
  Implemented as a versioned binary property-list container with a 512 MiB
  import limit. `HistoryBackupView` is embedded in History & Backup settings. SQLite
  backup copies committed WAL pages and switches the snapshot to DELETE mode
  before archiving it. Restore uses SQLite's atomic backup transaction to
  replace the contents of the open database, validates and migrates it, and
  saves the salt before allowing a fresh launch. All store access is blocked
  after successful restore until the app is reopened. A persisted rollback
  journal restores the old database and salt after interrupted restores before
  settings/account initialization. Recovery archives remain in `Backups`.
  Core backup/restore tests and the Debug build pass. The user has checked the
  settings layout; native backup file-panel UI still needs manual smoke testing
  because automated app UI inspection timed out during implementation.

- [x] Add an **Observed quota consumed** summary for the currently selected
  quota window and visible date interval. Sum the monotonic remaining-quota
  decreases within each reset cycle so multiple cycles may legitimately exceed
  100% (for example, `50% + 80% + 90% = 220%`). Include the current unfinished
  cycle and let the quota-window picker expose every returned window, including
  shorter windows currently hidden when a weekly window exists. Never add
  different quota-window types together because five-hour and weekly limits can
  describe the same underlying usage. Derive this metric from raw samples and
  reset boundaries rather than smoothed chart points. If a
  cycle or selected interval contains an unobserved boundary, stale period, or
  retention gap that prevents an exact baseline or ending value, present the
  result explicitly as a lower bound such as **At least 220% observed**, and
  expose the incomplete-data cue instead of fabricating missing consumption.
  Add tests for complete cycles, partial cycles, interval boundaries, resets,
  missing samples, and totals greater than 100%.

- [x] Add calendar-period browsing to Quota History without removing the
  existing current-cycle and rolling 7-, 14-, and 30-day views. Organize the
  primary control as **Current cycle / Last 7 days / Last 14 days / Last month /
  Browse**; only Browse reveals **Week / Month** and calendar navigation. In
  Browse mode, use previous/next arrows plus a centered exact range label to
  browse this week, last week, older complete weeks, this month, last month,
  and older complete months. Disable navigation into future periods and provide
  a compact action to return to the current week or month. Resolve natural week
  and month boundaries with the user's current calendar and time zone. Query
  the selected interval lazily from SQLite instead of relying on the model's
  current 30-day in-memory quota snapshot, and stop at the oldest retained data;
  an empty or retention-pruned period must show an honest no-data state. Keep
  the summary, chart, gaps, reset-cycle segmentation, and CSV/account isolation
  scoped to the selected quota window and displayed interval.

- [x] Rebuild the Usage History title area as a system-style translucent glass
  header. Keep a compact 14-point gap between the title banner and the initial
  Quota History card, keep the header visually fixed, and let quota/token
  content scroll visibly beneath its material so the glass responds to the
  content behind it. Preserve native window safe areas and traffic-light
  placement.

- [ ] Redesign the Token Activity panel in a future pass. Keep the current data,
  range behavior, account isolation, and hover accuracy intact until the visual
  and interaction requirements are specified.
  - [x] Make the selected bar respond without changing chart geometry, keep the
    dashed rule centered on the real plotted bar, and let the opaque tooltip
    follow the pointer with four-edge clamping across 7-day, 30-day, 90-day,
    one-year, and all-data ranges.
  - [ ] Complete the remaining visual and data-presentation redesign after its
    requirements are specified.

- [x] Make the entire Settings row open one categorized settings window.
  Consolidate general, menu-bar/popover, history/backup, and developer controls
  while preserving existing preference keys and values. Embed About/update
  information as the final sidebar category.
- [x] Add a lightweight periodic refresh and visibly mark stale data when the
  Codex service is unavailable. Continue responding immediately to App Server
  rate-limit update notifications.
- [x] Add optional notifications when a window first moves above its ideal
  consumption pace or remaining quota crosses a user-selected threshold.
- [x] Add an optional launch-at-login setting using Apple's native APIs.
- [x] Add a display preference for compact, percentage-only, and progress-plus-
  percentage menu bar styles.
- [x] Add unit tests for quota clamping, window start calculation, reset-time
  boundaries, and pace classification before expanding the pacing UI.

## Verification

After every successful Git commit, automatically push the current branch to
its configured GitHub remote and verify that the remote commit matches local
`HEAD`. Do not create a commit merely because files changed; this rule applies
only after a commit has already been requested or created as part of the task.

Build from the repository root with Xcode 27 beta or later:

```bash
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer xcodebuild \
  -project CodexMeter.xcodeproj \
  -scheme CodexMeter \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

If the active developer directory points only to Command Line Tools, set
`DEVELOPER_DIR` to an installed Xcode for that command. Before committing, also
run the core unit tests and whitespace check. Changes to `MenuBarExtra`, its
label, or the popover layout also require a UI smoke test: launch exactly one
app instance, click the status item, and confirm the popover opens and its
controls respond.

```bash
swift test
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer bash Scripts/test_push_service.sh
git diff --check
```

`Package.swift` deliberately exposes only `CodexMeter/Core` as the testable
Swift Package target; the macOS app continues to compile the same source through
the Xcode project.
The push integration script compiles the actual delivery service with fake
preferences and URLProtocol responses; it must never contact real endpoints
or read/write the maintainer's Keychain.
