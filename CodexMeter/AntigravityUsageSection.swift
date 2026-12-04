import SwiftUI

/// Displays Antigravity token consumption overview, context-cache efficiency,
/// and per-model Input / Cache Read / Output breakdown inside the popover.
struct AntigravityUsageSection: View {
    private enum ModelScope: String, CaseIterable, Identifiable {
        case thirtyDays
        case allTime

        var id: String { rawValue }
    }

    let telemetry: AntigravityTelemetrySnapshot
    let appearance: MenuBarAppearance
    var showsBudgetHint: Bool = false
    var onOpenSettings: (() -> Void)? = nil
    @State private var modelScope: ModelScope = .thirtyDays
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsBudgetHint && !telemetry.hasOfficialQuotaWindows {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(L10n.string("antigravity.budget_mode_hint"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let onOpenSettings {
                        Spacer(minLength: 4)
                        Button(L10n.string("antigravity.calibrate_action"), action: onOpenSettings)
                            .buttonStyle(.link)
                            .font(.caption2)
                    }
                }
            }

            overviewBlock

            if let statusLine = telemetry.statusLine,
               statusLine.contextWindow != nil || statusLine.estimatedSessionUSD != nil {
                Divider()
                cliSessionBlock(statusLine)
            }

            if !displayedModels.isEmpty {
                Divider()
                modelsBlock
            } else if telemetry.periods.lifetime.totalTokens == 0 && telemetry.windows.isEmpty {
                Text(L10n.string("antigravity.empty_hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Overview & Cache Hit Rate

    private var overviewBlock: some View {
        let periods = telemetry.periods
        let cacheReference = periods.thirtyDays.promptTokens > 0
            ? periods.thirtyDays
            : periods.lifetime

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.string("antigravity.overview.title"))
                    .font(.subheadline.weight(.semibold))

                Spacer()

                if let activeModel = telemetry.statusLine?.activeModelDisplayName
                    ?? telemetry.modelsThirtyDays.first?.displayName
                    ?? telemetry.modelsAllTime.first?.displayName {
                    Text(activeModel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 16) {
                periodColumn(
                    title: L10n.string("antigravity.period.today"),
                    tokens: periods.today.totalTokens,
                    prominent: true
                )
                Spacer(minLength: 4)
                periodColumn(
                    title: L10n.string("antigravity.period.seven_days"),
                    tokens: periods.sevenDays.totalTokens,
                    prominent: false
                )
                periodColumn(
                    title: L10n.string("antigravity.period.thirty_days"),
                    tokens: periods.thirtyDays.totalTokens,
                    prominent: false
                )
            }

            cacheRow(for: cacheReference)

            Text(tokenSplitText(for: periods.thirtyDays.totalTokens > 0 ? periods.thirtyDays : periods.lifetime))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func periodColumn(title: String, tokens: Int64, prominent: Bool) -> some View {
        VStack(alignment: prominent ? .leading : .trailing, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(compact(tokens))
                .font(prominent ? .title3.weight(.semibold).monospacedDigit() : .subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }

    private func cacheRow(for counts: AntigravityTokenCounts) -> some View {
        let percent = counts.cacheHitFraction.map { $0 * 100 }
        let tint = appearance.normalColor.swiftUIColor(for: colorScheme)

        return VStack(spacing: 5) {
            HStack {
                Label(L10n.string("antigravity.cache.hit_rate"), systemImage: "bolt.horizontal.circle")
                Spacer()
                Text(counts.cacheHitPercent.map { "\($0)%" } ?? "—")
                    .monospacedDigit()
            }
            .font(.caption)

            ProgressView(value: percent ?? 0, total: 100)
                .tint(tint)
                .id(colorScheme)
                .opacity(percent == nil ? 0.25 : 1)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - CLI Session Strip

    private func cliSessionBlock(_ statusLine: AntigravityStatusLineSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let context = statusLine.contextWindow {
                HStack {
                    Label(L10n.string("antigravity.cli.context_window"), systemImage: "text.word.spacing")
                    Spacer()
                    if context.windowSize > 0 {
                        Text("\(compact(context.usedTokens)) / \(compact(context.windowSize)) (\(Int(context.usedPercent.rounded()))%)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(Int(context.usedPercent.rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }

            if let usd = statusLine.estimatedSessionUSD {
                HStack {
                    Label(L10n.string("antigravity.cli.session_cost"), systemImage: "dollarsign.circle")
                    Spacer()
                    Text(String(format: "$%.2f", locale: L10n.locale, usd))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
    }

    // MARK: - Per-Model Breakdown

    private var effectiveScope: ModelScope {
        if modelScope == .thirtyDays && telemetry.modelsThirtyDays.isEmpty && !telemetry.modelsAllTime.isEmpty {
            return .allTime
        }
        return modelScope
    }

    private var displayedModels: [AntigravityModelUsage] {
        switch effectiveScope {
        case .thirtyDays:
            return Array(telemetry.modelsThirtyDays.prefix(6))
        case .allTime:
            return Array(telemetry.modelsAllTime.prefix(6))
        }
    }

    private var scopeTotalTokens: Int64 {
        let source = effectiveScope == .thirtyDays ? telemetry.modelsThirtyDays : telemetry.modelsAllTime
        return source.reduce(0) { AntigravityTokenCounts.saturatingAdd($0, $1.tokens.totalTokens) }
    }

    private var modelsBlock: some View {
        let total = max(1, scopeTotalTokens)
        let barTint = appearance.timeColor.swiftUIColor(for: colorScheme)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Text(L10n.string("antigravity.models.title"))
                    .font(.subheadline.weight(.semibold))

                Spacer()

                if !telemetry.modelsThirtyDays.isEmpty && telemetry.modelsThirtyDays != telemetry.modelsAllTime {
                    Picker(L10n.string("antigravity.models.title"), selection: $modelScope) {
                        Text(L10n.string("antigravity.models.scope.thirty_days")).tag(ModelScope.thirtyDays)
                        Text(L10n.string("antigravity.models.scope.all")).tag(ModelScope.allTime)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.mini)
                    .fixedSize()
                }
            }

            ForEach(displayedModels) { model in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(model.displayName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)

                        Text(L10n.format("antigravity.models.turns_format", model.turnCount))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)

                        Spacer(minLength: 6)

                        Text(compact(model.tokens.totalTokens))
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }

                    ProgressView(
                        value: min(100, max(0, Double(model.tokens.totalTokens) / Double(total) * 100)),
                        total: 100
                    )
                    .tint(barTint)
                    .id(colorScheme)

                    Text(tokenSplitText(for: model.tokens))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func tokenSplitText(for counts: AntigravityTokenCounts) -> String {
        L10n.format(
            "antigravity.tokens.breakdown_format",
            compact(counts.inputTokens),
            compact(counts.cacheReadTokens),
            compact(counts.outputTokens)
        )
    }

    private func compact(_ value: Int64) -> String {
        CompactTokenFormatter.string(value, locale: L10n.locale)
    }
}
