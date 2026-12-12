import AppKit
import SwiftUI
import TokenBarWidgetShared

struct DashboardAccountCard: View {
    @ObservedObject var store: AppStore
    let account: AccountConfig
    let menuMetrics: [MenuQuotaMetric]
    let pinnedIDs: Set<String>
    @Binding var expandedAccounts: Set<UUID>
    @FocusState.Binding var focusedWindow: WindowAnalysisTarget?
    @Binding var accountPendingRemoval: AccountConfig?
    let openWindowAnalysis: (WindowAnalysisTarget) -> Void
    @Environment(\.dashboardCountdownsPaused) private var countdownsPaused

    var body: some View {
        let expanded = expandedAccounts.contains(account.id)
        let reading = store.presentationReading(for: account, range: expanded ? store.trendRange : .hour)
        let fresh = reading?.isFresh(at: store.now) == true
        let presentation = Self.accountPresentation(for: account, product: reading?.product)
        let identity = store.accountRegistry.accountIdentityLabel(account)
        let identityHelp = store.accountRegistry.accountIdentityHelp(account)
        let service = account.serviceSummary(reading: reading)
        let status = reading?.displayStatus(at: store.now)
        let usageStage = fresh ? reading?.codexUsageStage : nil
        let statusTitle = usageStage?.title ?? status?.title ?? "等待首次读取"
        let statusColor: Color = if usageStage == .points || usageStage == .exhausted || usageStage == .reserve || status == .needsAuth {
            .orange
        } else if fresh && usageStage != .unconfirmed {
            PanelStyle.healthy
        } else {
            .secondary
        }
        let isFavorite = store.insightPreferences.favorites.contains(account.id)
        let disclosureHint = expanded ? "收起账号详情" : "展开账号详情"
        return VStack(alignment: .leading, spacing: expanded ? 12 : 8) {
            HStack(spacing: 5) {
                Button {
                    if expanded { expandedAccounts.remove(account.id) }
                    else { expandedAccounts.insert(account.id) }
                } label: {
                    HStack(spacing: 9) {
                        serviceIcon(presentation)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(identity)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(2).truncationMode(.middle)
                                .fixedSize(horizontal: false, vertical: true)
                                .help(identityHelp)
                            HStack(spacing: 5) {
                                Text(service).lineLimit(1).help(service)
                                Circle()
                                    .fill(statusColor)
                                    .frame(width: 5, height: 5)
                                Text(statusTitle).fixedSize().foregroundStyle(fresh && usageStage == nil ? Color.secondary : statusColor)
                                if fresh, let reading, let alert = accountAlert(reading) {
                                    alertLabel(alert)
                                }
                            }
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(identity)，\(service)，\(statusTitle)")
                .accessibilityValue(expanded ? "已展开" : "已折叠")
                .accessibilityHint(identityHelp == identity ? disclosureHint : identityHelp + "\n" + disclosureHint)
                Button { store.storeInsights.toggleFavorite(account) } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isFavorite ? Color.orange : .secondary)
                        .frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isFavorite ? "取消关注" : "关注账号")
                .accessibilityLabel("\(isFavorite ? "取消关注" : "关注") \(identity)")
            }

            if let reading {
                if expanded {
                    Divider()
                    if reading.visibleWindows.isEmpty && !reading.hasVisibleSupplementalQuota && !reading.hasUsageMetrics {
                        Text(fresh ? "暂无可显示额度" : "—")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else if !reading.visibleWindows.isEmpty {
                        VStack(spacing: 12) {
                            ForEach(reading.visibleWindows) { window in
                                let metric = menuMetrics.first { $0.kind != .credits && $0.windowID == window.id }
                                quotaRow(window, account: account, reading: reading, fresh: fresh, menuMetric: metric, pinnedIDs: pinnedIDs)
                            }
                        }
                    }
                    if reading.hasUsageMetrics { UsageMetricsView(reading: reading, now: store.now, expanded: true) }
                    if reading.credits != nil || reading.unlimitedCredits {
                        HStack {
                            smallMetric("点数", value: reading.unlimitedCredits ? "不限量" : formatted(reading.credits), reading: reading)
                            Spacer()
                            if let metric = menuMetrics.first(where: { $0.kind == .credits }) {
                                menuPinButton(metric, pinned: pinnedIDs.contains(metric.id))
                            }
                        }
                    }
                    if let count = ResetCardAvailability(reading: reading, at: store.now).availableCount {
                        smallMetric("重置卡", value: "\(count) 张", reading: reading)
                    }
                } else {
                    compactSummary(account: account, reading: reading, fresh: fresh)
                    if let forecast = store.dashboardForecastCache.forecast(accountID: account.id, reading: reading, now: store.now) {
                        Text(forecast.text)
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .lineLimit(1).help(forecast.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(forecast.accessibilityLabel)
                    }
                    let missing = ClaudeResetDeadline.rows(account: account, reading: reading).filter { $0.date == nil }
                    if !missing.isEmpty {
                        Text(missing.map(\.label).joined(separator: "、") + "未提供")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                if !fresh, !reading.detail.isEmpty, expanded || reading.hasVisibleQuota {
                    Text(reading.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(expanded ? nil : 1).help(reading.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let observation = AccountReadingPresentation(reading: reading, at: store.now).observation() {
                    Text(observation)
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }
                if expanded { accountDetails(account, reading: reading, fresh: fresh) }
            } else if expanded {
                sourceDetails(account)
                officialUsageLink(account, reading: nil)
                removeButton(account)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tokenSurface(padding: 11)
        .overlay {
            if expanded {
                RoundedRectangle(cornerRadius: 12).strokeBorder(PanelStyle.tint.opacity(0.55), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func serviceIcon(_ presentation: (symbol: String, color: Color)) -> some View {
        Group {
            if let key = ProviderCatalog.shared.logo(kind: account.provider.rawValue, serviceLabel: account.serviceLabel),
               let image = BrandLogo.image(key, size: 17) {
                Image(nsImage: image).renderingMode(.template).resizable().scaledToFit().frame(width: 18, height: 18)
            } else {
                Image(systemName: presentation.symbol).font(.system(size: 14, weight: .semibold))
            }
        }
        .foregroundStyle(presentation.color)
        .frame(width: 30, height: 30)
        .background(presentation.color.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityHidden(true)
    }

    private func compactSummary(account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        let windows = reading.visibleWindows
        let count = ResetCardAvailability(reading: reading, at: store.now).availableCount
        let hasCredits = reading.credits != nil || reading.unlimitedCredits
        let report = ReportedResetCards.forDisplay(reading: reading)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(windows) { window in
                compactWindow(window, account: account, reading: reading, fresh: fresh)
            }
            if hasCredits || count != nil {
                MetricFlowLayout(horizontalSpacing: 16, verticalSpacing: 5) {
                    if hasCredits {
                        compactSupplement("点数", value: reading.unlimitedCredits ? "不限量" : formatted(reading.credits), reading: reading)
                    }
                    if let count {
                        compactSupplement("重置卡", value: "\(count) 张", reading: reading)
                    }
                }
            }
            if windows.isEmpty, !hasCredits, count == nil {
                if reading.hasUsageMetrics {
                    UsageMetricsView(reading: reading, now: store.now)
                } else if report == nil {
                    let notice = fresh ? "暂无可显示额度" : (reading.detail.isEmpty ? reading.displayStatus(at: store.now).title : reading.detail)
                    Text(notice).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(2).help(notice).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let report { reportedResetCardSummary(report) }
        }
    }

    @ViewBuilder
    private func compactWindow(_ window: QuotaWindow, account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        let target = analysisTarget(for: window, account: account, reading: reading)
        let name = shortWindowTitle(window)
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        let fullTitle = window.title + (window.model.map { " · " + $0 } ?? "")
        let hasBalance = !window.unlimited && (window.remainingPercent != nil || window.remaining != nil)
        let pace = QuotaUsageAnalysis.cyclePace(window: window, reading: reading, now: store.now)
        let spoken = (hasBalance ? "剩余 " : "") + presentation.value(window.displayValue)
            + (pace.map { "，" + $0.markerDescription } ?? "")
        let tint: Color = fresh ? quotaColor(window.unlimited ? nil : window.remainingPercent) : .secondary
        let resetText = compactReset(window.resetsAt, fresh: fresh)
        let content = HStack(spacing: 8) {
            Text(window.model.map { name + " · " + $0 } ?? name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .frame(width: window.model == nil ? 62 : 96, alignment: .leading)
            if presentation.observedAt != nil, !window.unlimited, let percent = window.remainingPercent {
                QuotaPaceTrack(remainingPercent: percent, tint: tint, pace: pace)
            } else {
                Spacer(minLength: 0)
            }
            Text(presentation.value(window.displayValue))
                .font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.75)
                .frame(minWidth: 51, alignment: .trailing).layoutPriority(1)
            if let resetText {
                HStack(spacing: 3) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 9))
                    Text(resetText).monospacedDigit()
                }
                .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize()
                .frame(minWidth: 85, alignment: .trailing)
            }
            if target != nil {
                Image(systemName: "chart.xyaxis.line").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(PanelStyle.tint)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
        .contentShape(Rectangle())
        let label = [fullTitle + "，" + spoken, resetText.map { "重置 " + $0 }, presentation.observation()]
            .compactMap { $0 }.joined(separator: "，")
        if let target {
            Button { openWindowAnalysis(target) } label: { content }
                .buttonStyle(.plain)
                .focused($focusedWindow, equals: target)
                .help(label + "，查看用量分析")
                .accessibilityLabel(label)
                .accessibilityHint("查看此窗口的用量分析")
        } else {
            content.help(label).accessibilityRepresentation { Text(label) }
        }
    }

    private func compactReset(_ date: Date?, fresh: Bool) -> String? {
        guard let date, ResetCalendarInstant.isValid(date) else { return nil }
        if date <= store.now { return "待更新" }
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let prefix = calendar.isDate(date, inSameDayAs: store.now) ? "今天 " :
            "\(parts.month ?? 0)/\(parts.day ?? 0) "
        return (fresh ? "" : "~") + prefix + String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private func analysisTarget(for window: QuotaWindow, account: AccountConfig, reading: AccountReading) -> WindowAnalysisTarget? {
        guard account.enabled, let semantics = QuotaAnalysisRow.semantics(for: window, in: reading) else { return nil }
        return WindowAnalysisTarget(accountID: account.id, window: semantics)
    }

    private func compactSupplement(_ label: String, value: String, reading: AccountReading) -> some View {
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            Text(presentation.value(value)).fontWeight(.semibold).foregroundStyle(presentation.freshness == .fresh ? .primary : .secondary)
        }
        .font(.system(size: 11)).monospacedDigit()
        .accessibilityElement(children: .combine)
        .help(presentation.observation() ?? label)
    }

    private func shortWindowTitle(_ window: QuotaWindow) -> String {
        let label = window.label.replacingOccurrences(of: " ", with: "")
        switch window.group {
        case "reserve": return "Reserve" + (window.model.map { " " + $0 } ?? "") + " " + label
        case "code-review": return "审查 " + label
        case "additional": return "附加 " + label
        default: return label
        }
    }

    private func accountAlert(_ reading: AccountReading) -> String? {
        let alerts = reading.visibleWindows.compactMap {
            $0.alert(at: store.now, resetHours: store.noticePreferences.resetHours,
                     resetMinimumPercent: store.noticePreferences.resetMinimumPercent)
        }
        return alerts.contains("即将重置") ? "即将重置" : alerts.first
    }

    private func alertLabel(_ alert: String) -> some View {
        let tint = alert == "即将重置" ? PanelStyle.low : PanelStyle.caution
        return Text(alert).font(.system(size: 9, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(tint.opacity(0.1), in: Capsule())
            .fixedSize()
    }

    private func menuPinButton(_ metric: MenuQuotaMetric, pinned: Bool) -> some View {
        let action = pinned ? "从菜单栏移除" : "在菜单栏显示"
        return Button { store.menuBarPresenter.setMenuMetric(metric, enabled: !pinned) } label: {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(pinned ? PanelStyle.tint : .secondary)
                .frame(width: 25, height: 25)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(action + " · " + metric.windowLabel)
        .accessibilityLabel(action + " " + metric.accountName + " " + metric.windowLabel)
        .accessibilityValue(pinned ? "已显示" : "未显示")
    }

    private func quotaRow(_ window: QuotaWindow, account: AccountConfig, reading: AccountReading, fresh: Bool,
                          menuMetric: MenuQuotaMetric?, pinnedIDs: Set<String>) -> some View {
        let pace = QuotaUsageAnalysis.cyclePace(window: window, reading: reading, now: store.now)
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(window.title).font(.system(size: 12, weight: .medium))
                    if let model = window.model, !model.isEmpty {
                        Text(model).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if fresh, let alert = window.alert(at: store.now, resetHours: store.noticePreferences.resetHours,
                                                  resetMinimumPercent: store.noticePreferences.resetMinimumPercent) {
                    alertLabel(alert)
                }
                Text(presentation.value(window.displayValue))
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(fresh ? quotaColor(window.unlimited ? nil : window.remainingPercent) : .secondary)
                    .accessibilityLabel(presentation.value(window.displayValue) + (pace.map { "，" + $0.markerDescription } ?? ""))
                    .help(presentation.observation() ?? window.title)
                if let target = analysisTarget(for: window, account: account, reading: reading) {
                    Button { openWindowAnalysis(target) } label: {
                        Image(systemName: "chart.xyaxis.line").frame(width: 25, height: 25)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.tint)
                    .focused($focusedWindow, equals: target)
                    .help("查看此窗口的用量分析")
                    .accessibilityLabel("分析 " + window.title + (window.model.map { " · " + $0 } ?? ""))
                }
                if let menuMetric, window.supportsMenuBar {
                    menuPinButton(menuMetric, pinned: pinnedIDs.contains(menuMetric.id))
                }
            }
            if presentation.observedAt != nil, !window.unlimited, let percent = window.remainingPercent {
                QuotaPaceTrack(remainingPercent: percent, tint: fresh ? quotaColor(percent) : .secondary, pace: pace)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .help(pace?.markerDescription ?? [window.title + "，剩余 " + presentation.value(window.displayValue), presentation.observation()].compactMap { $0 }.joined(separator: "；"))
            }
            HStack {
                if let remaining = window.remaining, let limit = window.limit, window.unit != "percent" {
                    Text(presentation.value("\(formatted(remaining)) / \(formatted(limit)) \(window.unit)"))
                }
                Spacer(minLength: 4)
                if let reset = window.resetsAt {
                    if fresh {
                        if countdownsPaused {
                            Text(countdown(to: reset, now: .now)).monospacedDigit()
                                .help(reset.formatted(date: .complete, time: .complete))
                        } else {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(countdown(to: reset, now: context.date)).monospacedDigit()
                            }
                            .help(reset.formatted(date: .complete, time: .complete))
                        }
                    } else {
                        Text(presentation.value(reset.formatted(date: .abbreviated, time: .shortened)) + " 重置")
                            .monospacedDigit()
                            .help(presentation.observation() ?? window.title)
                    }
                }
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            QuotaTrendView(window: window, reading: reading, now: store.now, expectedRange: store.trendRange)
        }
    }

    private func smallMetric(_ label: String, value: String, reading: AccountReading) -> some View {
        let presentation = AccountReadingPresentation(reading: reading, at: store.now)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).foregroundStyle(.secondary)
            Text(presentation.value(value)).fontWeight(.medium).monospacedDigit()
                .foregroundStyle(presentation.freshness == .fresh ? .primary : .secondary)
        }.font(.system(size: 11))
        .help(presentation.observation() ?? label)
    }

    private func accountDetails(_ account: AccountConfig, reading: AccountReading, fresh: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if let email = store.accountRegistry.accountEmail(account) {
                Label(email, systemImage: "envelope")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .help(store.accountRegistry.accountIdentityHelp(account))
                    .accessibilityLabel("邮箱，" + email)
            }
            sourceDetails(account)
            officialUsageLink(account, reading: reading)
            if fresh, !reading.detail.isEmpty {
                Text(reading.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            let cardAvailability = ResetCardAvailability(reading: reading, at: store.now)
            if !cardAvailability.visibleCards.isEmpty {
                resetCardItems(cardAvailability)
            }
            if let report = ReportedResetCards.forDisplay(reading: reading) {
                reportedResetCardSummary(report)
                if let observed = report.detailsAt {
                    Text("\(report.provenance == .officialWeb ? "核验" : "确认")于 \(observed.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                resetCardItems(report.availability(at: store.now))
            }
            HStack {
                Text("检查于 \(reading.checkedAt.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                Spacer()
                removeButton(account)
            }
        }
    }

    @ViewBuilder
    private func officialUsageLink(_ account: AccountConfig, reading: AccountReading?) -> some View {
        if let page = OfficialUsagePage.destination(for: account, reading: reading) {
            Link(destination: page.url) {
                Label("官方用量页", systemImage: "arrow.up.right.square")
            }
            .font(.caption)
            .accessibilityLabel(page.accessibilityLabel)
        }
    }

    private func reportedResetCardSummary(_ report: ReportedResetCards) -> some View {
        let count = report.availability(at: store.now).availableCount
        return Text("重置卡 \(count.map { "\($0) 张" } ?? "数量待确认") · \(report.sourceLabel(at: store.now))")
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func resetCardItems(_ availability: ResetCardAvailability) -> some View {
        ForEach(availability.visibleCards) { item in
            HStack(alignment: .top, spacing: 8) {
                Label("\(item.card.displayTitle) \(item.index + 1)", systemImage: "ticket")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(resetCardStatus(item.card.status))
                    if let expiry = item.card.expiresAt {
                        Text("\(expiry.formatted(date: .abbreviated, time: .shortened)) 到期")
                    } else {
                        Text("到期时间未提供")
                    }
                    if let granted = item.card.grantedAt {
                        Text("\(granted.formatted(date: .abbreviated, time: .shortened)) 领取")
                    } else if let starts = item.card.startsAt {
                        Text("\(starts.formatted(date: .abbreviated, time: .shortened)) 起可用")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private func sourceDetails(_ account: AccountConfig) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("数据源 · " + sourceMethod(account.method))
                .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            Text(sourceLocation(account))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if account.method == .snapshotSSH, account.sshUseSudo == true {
                Text("使用已有 sudo 只读权限")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !account.sourceAccountID.isEmpty {
                Text("账号 ID · " + account.sourceAccountID)
                    .font(.system(size: 10)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func sourceMethod(_ method: ConnectionMethod) -> String {
        switch method {
        case .localFile: return "凭据文件"
        case .keychain: return "钥匙串"
        case .grokCLI: return "本机 CLI"
        case .snapshotFile: return "本地 JSON"
        case .snapshotURL: return "HTTPS JSON"
        case .snapshotSSH: return "SSH JSON"
        }
    }

    private func sourceLocation(_ account: AccountConfig) -> String {
        guard !account.location.isEmpty else { return "演示来源" }
        if account.method == .snapshotSSH {
            return (account.sshHost ?? "未设置主机") + ":" + account.location
        }
        guard account.method == .snapshotURL, var components = URLComponents(string: account.location) else { return account.location }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "HTTPS 数据源"
    }

    private func removeButton(_ account: AccountConfig) -> some View {
        HStack(spacing: 14) {
            Button("关闭此账号") { store.accountRegistry.setAccountEnabled(account, enabled: false) }
                .foregroundStyle(.secondary)
            Button("移除此账号", role: .destructive) { accountPendingRemoval = account }
                .foregroundStyle(.red.opacity(0.85))
        }
        .buttonStyle(.plain).font(.system(size: 10))
    }

    private func formatted(_ value: Double?) -> String {
        guard let value else { return "未提供" }
        return value.formatted(.number.precision(.fractionLength(0...2)))
    }

    private func countdown(to date: Date, now: Date) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.up))
        guard seconds > 0 else { return "等待重置后更新" }
        let days = seconds / 86400, hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60, remainder = seconds % 60
        if days > 0 { return String(format: "%d天 %02d:%02d:%02d 后重置", days, hours, minutes, remainder) }
        if hours > 0 { return String(format: "%d:%02d:%02d 后重置", hours, minutes, remainder) }
        return String(format: "%d:%02d 后重置", minutes, remainder)
    }

    private func resetCardStatus(_ status: String) -> String {
        switch status.lowercased() {
        case "available", "active", "unused": return "可用"
        case "used", "redeemed": return "已使用"
        case "expired": return "已过期"
        case "redeeming": return "使用中"
        default: return "待确认"
        }
    }

    private func quotaColor(_ percent: Double?) -> Color {
        guard let percent else { return .primary }
        return percent < 20 ? PanelStyle.low : percent < 50 ? PanelStyle.caution : PanelStyle.healthy
    }

    static func accountPresentation(for account: AccountConfig, product: String? = nil) -> (symbol: String, color: Color) {
        ProviderDisplayMetadata.presentation(kind: account.provider.rawValue, service: account.displayService,
            providerKey: AccountDisplayOrder.providerKey(
                product: product ?? (account.provider == .snapshot ? nil : account.provider.rawValue),
                provider: account.displayService, sourceID: account.orderingSourceID))
    }

}
