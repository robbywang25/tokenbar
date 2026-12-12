import SwiftUI
import WidgetKit
#if canImport(TokenBarWidgetShared)
import TokenBarWidgetShared
#endif

struct TokenBarWidgetView: View {
    let entry: TokenBarWidgetEntry
    var familyOverride: WidgetFamily? = nil
    @Environment(\.widgetFamily) private var widgetFamily
    @Environment(\.colorScheme) private var colorScheme
    private var family: WidgetFamily { familyOverride ?? widgetFamily }

    var body: some View {
        let visible = accounts
        Group {
            if visible.isEmpty {
                emptyState
            } else if family == .systemSmall, let account = visible.first {
                smallAccount(account)
            } else {
                accountList(visible)
            }
        }
        .privacySensitive()
    }

    private var accounts: [TokenBarWidgetAccount] {
        Array((family == .systemSmall ? entry.snapshot.rankedAccounts(at: entry.date) : entry.snapshot.displayOrderedAccounts())
            .prefix(family == .systemSmall ? 1 : family == .systemMedium ? 3 : 6))
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading
            VStack(spacing: 5) {
                Text("—").font(.system(size: 28, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                Text("打开 TokenBar\n查看账号状态")
                    .font(.system(size: 12, weight: .medium)).lineSpacing(2)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var heading: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1.5) {
                Capsule().frame(width: 10, height: 2)
                Capsule().frame(width: 6, height: 2)
                Capsule().frame(width: 8, height: 2)
            }
            .foregroundStyle(accent).accessibilityHidden(true)
            Text("TokenBar").font(.system(size: 10, weight: .bold, design: .rounded))
        }
    }

    private func smallAccount(_ account: TokenBarWidgetAccount) -> some View {
        let metrics = account.displayMetrics(limit: 2)
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                heading
                Spacer(minLength: 0)
                Text(service(account)).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            identityLabel(account, size: 12).padding(.top, 2)
            urgencyLine(account, fontSize: 9)
            Spacer(minLength: 0)
            if let primary = metrics.first {
                ForEach(metrics) { metric in
                    let prominent = metric.id == primary.id
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(metric.label).font(.system(size: 10, weight: .medium)).lineLimit(1)
                            .minimumScaleFactor(0.85).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        metricValue(metric, account: account, prominent: prominent)
                    }
                    quotaProgress(metric, account: account).padding(.vertical, 1)
                    resetTime(metric, account: account, fontSize: 8.5, compact: false)
                }
            } else {
                Text("—").font(.system(size: 26, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(observation(account)).font(.system(size: 8)).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                resetCardBadge(account)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(account))
    }

    private func accountList(_ accounts: [TokenBarWidgetAccount]) -> some View {
        let compact = family == .systemMedium
        let spacing: CGFloat = compact ? 3 : 8
        return VStack(alignment: .leading, spacing: spacing) {
            HStack {
                heading
                Spacer(minLength: 4)
                if entry.snapshot.accountCount > accounts.count {
                    Text("另 \(entry.snapshot.accountCount - accounts.count) 个")
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                }
            }
            ForEach(accounts) { account in
                accountRow(account, compact: compact)
                    .overlay(alignment: .bottom) {
                        if account.id != accounts.last?.id {
                            Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 0.5)
                                .offset(y: spacing / 2).accessibilityHidden(true)
                        }
                    }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func accountRow(_ account: TokenBarWidgetAccount, compact: Bool) -> some View {
        let metrics = account.displayMetrics(limit: family == .systemLarge ? 3 : 2)
        return VStack(alignment: .leading, spacing: compact ? 0 : 1) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    identityLabel(account, size: compact ? 11.5 : 12)
                    Text(service(account)).font(.system(size: compact ? 8.5 : 9.5, weight: .medium))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .top, spacing: 6) {
                    if metrics.isEmpty {
                        Text("—").font(.system(size: 20, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                    } else {
                        ForEach(metrics) { metric in
                            VStack(alignment: .trailing, spacing: compact ? 0 : 1) {
                                if metric.id == "credits" {
                                    metricValue(metric, account: account, prominent: false)
                                    Text(metric.label).font(.system(size: 8)).foregroundStyle(.secondary).lineLimit(1)
                                } else {
                                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                                        Text(metric.label).font(.system(size: compact ? 8 : 9, weight: .medium)).foregroundStyle(.secondary)
                                            .lineLimit(1).minimumScaleFactor(0.8)
                                        metricValue(metric, account: account, prominent: false)
                                    }
                                    quotaProgress(metric, account: account)
                                    resetTime(metric, account: account, fontSize: 8, compact: true)
                                }
                            }
                            .frame(width: metrics.count > 2 ? 62 : 78, alignment: .trailing)
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            HStack(spacing: 5) {
                urgencyLine(account, fontSize: compact ? 8 : 9)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Text(observation(account)).font(.system(size: 8)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                resetCardBadge(account)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(account))
    }

    @ViewBuilder
    private func quotaProgress(_ metric: TokenBarWidgetMetric, account: TokenBarWidgetAccount) -> some View {
        if let progress = TokenBarWidgetQuotaProgress(metric: metric, account: account, at: entry.date) {
            HStack(spacing: 2) {
                ForEach(0..<TokenBarWidgetQuotaProgress.segmentCount, id: \.self) { segment in
                    GeometryReader { geometry in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.primary.opacity(0.12))
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(progressColor(progress.tone))
                                    .frame(width: geometry.size.width * progress.fill(in: segment))
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 1.5))
                    }
                }
            }
            .frame(height: family == .systemSmall ? 5 : family == .systemMedium ? 3 : 4)
            .accessibilityHidden(true) // The account summary already reads the precise value and freshness.
        }
    }

    // The extension is compiled without the host's AppKit panel views.
    private func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        let rgb = colorScheme == .dark ? dark : light
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }

    private var accent: Color { adaptive(0x007663, 0x61DEC2) }

    private func progressColor(_ tone: TokenBarWidgetQuotaProgress.Tone) -> Color {
        switch tone {
        case .healthy: return adaptive(0x13834B, 0x59D893)
        case .warning: return adaptive(0xAF5A00, 0xFFB452)
        case .low: return adaptive(0xC43741, 0xFF737A)
        case .historical: return .secondary
        }
    }

    @ViewBuilder
    private func resetTime(_ metric: TokenBarWidgetMetric, account: TokenBarWidgetAccount,
                           fontSize: CGFloat, compact: Bool) -> some View {
        // Points have no declared reset cycle. Never borrow the account's
        // urgency window or another displayed metric's reset timestamp.
        if metric.id != "credits" {
            let date = Text(account.freshnessLevel(at: entry.date).formattedValue(resetDate(metric.resetsAt),
                                                                                observedAt: account.observedAt))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    if compact {
                        Image(systemName: "arrow.clockwise").font(.system(size: fontSize - 1))
                    } else {
                        Text("重置")
                    }
                    date
                }
                if compact {
                    // At three metrics per row, preserve cross-year times
                    // before reserving space for the decorative reset icon.
                    date.minimumScaleFactor(0.75)
                }
            }
            .font(.system(size: fontSize)).monospacedDigit().foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityLabel(resetAccessibility(metric, account: account))
        }
    }

    private func resetDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let nowYear = calendar.component(.year, from: entry.date)
        return WidgetResetTime.displayText(components: parts, currentYear: nowYear)
    }

    private func resetAccessibility(_ metric: TokenBarWidgetMetric, account: TokenBarWidgetAccount) -> String {
        guard let date = metric.resetsAt else { return metric.label + "，重置时间未知" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let style: TimeZone.NameStyle = calendar.timeZone.isDaylightSavingTime(for: date) ? .daylightSaving : .standard
        let tzName = calendar.timeZone.localizedName(for: style, locale: Locale(identifier: "zh_CN")) ?? calendar.timeZone.identifier
        guard let formatted = WidgetResetTime.accessibilityText(components: parts, timeZoneName: tzName) else {
            return metric.label + "，重置时间未知"
        }
        let value = account.freshnessLevel(at: entry.date).formattedValue(formatted, observedAt: account.observedAt)
        return metric.label + "，重置时间 " + value
    }

    @ViewBuilder
    private func urgencyLine(_ account: TokenBarWidgetAccount, fontSize: CGFloat) -> some View {
        if let urgency = account.urgency(at: entry.date), let window = account.urgencyWindow {
            let color = urgencyColor(urgency.level)
            HStack(spacing: 4) {
                Text(urgency.level.title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 3))
                    .fixedSize(horizontal: true, vertical: false)
                Text(window.label.replacingOccurrences(of: " ", with: "") + " · 需用 " + dailyValue(urgency.requiredDailyPercent) + "%/天")
                    .font(.system(size: fontSize)).foregroundStyle(.secondary)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            }
        }
    }

    private func urgencyColor(_ level: QuotaUrgencyLevel) -> Color {
        switch level {
        case .normal: return .secondary
        case .priority: return progressColor(.warning)
        case .urgent: return progressColor(.low)
        }
    }

    private func dailyValue(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    @ViewBuilder
    private func resetCardBadge(_ account: TokenBarWidgetAccount) -> some View {
        if let label = account.resetCardsLabel(at: entry.date) {
            Text(label).font(.system(size: 8, weight: .medium))
                .foregroundStyle(account.freshnessLevel(at: entry.date) == .fresh ? Color.primary : Color.secondary)
                .monospacedDigit().fixedSize(horizontal: true, vertical: false)
        }
    }

    private func metricValue(_ metric: TokenBarWidgetMetric, account: TokenBarWidgetAccount, prominent: Bool) -> some View {
        let fresh = account.freshnessLevel(at: entry.date) == .fresh
        let progress = TokenBarWidgetQuotaProgress(metric: metric, account: account, at: entry.date)
        return Text(account.displayValue(metric, at: entry.date))
            .font(.system(size: prominent ? 21 : family == .systemMedium ? 11.5 : 13, weight: .semibold, design: .rounded))
            .foregroundColor(fresh ? progress.map { progressColor($0.tone) } ?? .primary : .secondary)
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
    }

    private func identity(_ account: TokenBarWidgetAccount) -> String { account.email ?? "邮箱待确认" }

    private func identityLabel(_ account: TokenBarWidgetAccount, size: CGFloat) -> some View {
        let address = identity(account)
        return ViewThatFits(in: .horizontal) {
            Text(address).font(.system(size: size, weight: .semibold))
            if let separator = address.firstIndex(of: "@") {
                // Preserve the end of the local part (often an account
                // number) even when a long email needs an ellipsis.
                HStack(spacing: 0) {
                    Text(String(address[..<separator]))
                    Text(String(address[separator...]))
                }
                .font(.system(size: size * 0.8, weight: .semibold))
            }
        }
        .lineLimit(1).truncationMode(.middle)
    }

    private func service(_ account: TokenBarWidgetAccount) -> String {
        guard let plan = account.plan, !plan.isEmpty else { return account.provider }
        return account.provider + " · " + plan
    }

    private func observation(_ account: TokenBarWidgetAccount) -> String {
        account.observationText(at: entry.date)
    }

    private func accessibilitySummary(_ account: TokenBarWidgetAccount) -> String {
        let metrics = account.displayMetrics(limit: family == .systemLarge ? 3 : 2).map { metric in
            let value = account.displayValue(metric, at: entry.date)
            let reset = metric.id == "credits" ? "" : "，" + resetAccessibility(metric, account: account)
            return metric.label + "，" + value + reset
        }.joined(separator: "，")
        let cards = account.resetCardsLabel(at: entry.date).map { "，" + $0 } ?? ""
        let urgency: String
        if let assessment = account.urgency(at: entry.date), let window = account.urgencyWindow {
            urgency = "，" + assessment.level.title + "，" + window.label + "每天需使用 " + dailyValue(assessment.requiredDailyPercent) + "%"
        } else {
            urgency = ""
        }
        return identity(account) + "，" + service(account) + "，" + metrics + cards + urgency + "，" + observation(account)
    }
}
