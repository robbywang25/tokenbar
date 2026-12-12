import SwiftUI

/// A render-scoped mapping that preserves event order and skips removed accounts.
struct QuotaInsightRow: Identifiable {
    let event: QuotaInsightEvent
    let account: AccountConfig
    var id: String { event.id }

    static func make<Accounts: Sequence>(events: [QuotaInsightEvent], accounts: Accounts) -> [Self]
        where Accounts.Element == AccountConfig {
        var accountsByID: [UUID: AccountConfig] = [:]
        // Match first(where:) when persisted accounts contain duplicate IDs.
        for account in accounts where accountsByID[account.id] == nil {
            accountsByID[account.id] = account
        }
        return events.compactMap { event in
            guard let account = accountsByID[event.accountID] else { return nil }
            return Self(event: event, account: account)
        }
    }
}

struct CodingOnlyPillToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Text("只看 Coding")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isOn ? PanelStyle.tint : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(isOn ? PanelStyle.tint.opacity(0.12) : PanelStyle.secondarySurface,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("只看 Coding")
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
        .help("仅显示 Coding 类别账号")
    }
}

extension QuotaInsightEvent.Kind: CaseIterable {
    static var allCases: [Self] { [.low, .reset, .expiry, .authentication] }

    var title: String {
        switch self {
        case .low: return "余量不足"
        case .reset: return "新周期"
        case .expiry: return "重置卡"
        case .authentication: return "需登录"
        }
    }

    var symbol: String {
        switch self {
        case .low: return "gauge.with.dots.needle.0percent"
        case .reset: return "arrow.clockwise"
        case .expiry: return "calendar.badge.clock"
        case .authentication: return "person.crop.circle.badge.exclamationmark"
        }
    }

    var tint: Color {
        switch self {
        case .low: return PanelStyle.caution
        case .reset: return PanelStyle.tint
        case .expiry: return .indigo
        case .authentication: return PanelStyle.low
        }
    }
}

struct InsightDay: Identifiable {
    let id: Date
    let rows: [QuotaInsightRow]

    static func groups(_ rows: [QuotaInsightRow], kind: QuotaInsightEvent.Kind?, calendar: Calendar) -> [Self] {
        let filtered = rows.filter { kind == nil || $0.event.kind == kind }
        let grouped = Dictionary(grouping: filtered) { calendar.startOfDay(for: $0.event.createdAt) }
        return grouped.map { day, rows in
            Self(id: day, rows: rows.sorted { $0.event.createdAt > $1.event.createdAt })
        }.sorted { $0.id > $1.id }
    }

    func title(at now: Date, calendar: Calendar) -> String {
        if calendar.isDate(now, inSameDayAs: id) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(yesterday, inSameDayAs: id) {
            return "昨天"
        }
        return "\(calendar.component(.month, from: id)) 月 \(calendar.component(.day, from: id)) 日"
    }

    static func time(_ date: Date, calendar: Calendar) -> String {
        String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
    }
}

struct QuotaInsightsView: View {
    @ObservedObject var store: AppStore
    @State private var settings = false
    @State private var kind: QuotaInsightEvent.Kind?

    private var timeZone: TimeZone {
        TimeZone(identifier: store.calendarTimeZoneID) ?? .autoupdatingCurrent
    }

    var body: some View {
        let calendar = ResetCalendarDates.calendar(timeZone: timeZone)
        let events = store.storeInsights.visibleInsightEvents
        let rows = QuotaInsightRow.make(events: Array(events.reversed()), accounts: store.accounts)
        let days = InsightDay.groups(rows, kind: kind, calendar: calendar)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("提醒记录").font(.system(size: 13, weight: .semibold))
                Text("\(days.reduce(0) { $0 + $1.rows.count })")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(PanelStyle.tint)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(PanelStyle.tint.opacity(0.10), in: Capsule())
                Spacer()
                Button { settings.toggle() } label: {
                    Label("提醒设置", systemImage: "slider.horizontal.3")
                }
                .font(.system(size: 12, weight: .medium))
                .buttonStyle(.borderless)
                .foregroundStyle(PanelStyle.tint)
                .accessibilityValue(settings ? "已展开" : "已收起")
            }
            if settings {
                NoticeRuleEditor(store: store) { settings = false }
                    .tokenSurface()
            }
            if !rows.isEmpty || kind != nil {
                Picker("提醒类别", selection: $kind) {
                    Text("全部").tag(QuotaInsightEvent.Kind?.none)
                    ForEach(QuotaInsightEvent.Kind.allCases, id: \.self) { category in
                        Text(category.title).tag(Optional(category))
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if days.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "bell").font(.system(size: 24)).foregroundStyle(PanelStyle.tint)
                    Text(kind == nil ? "暂无提醒" : "暂无此类提醒").fontWeight(.semibold)
                    if kind != nil {
                        Button("查看全部提醒") { kind = nil }.buttonStyle(.link)
                    } else {
                        Text("已启用账号的余量、新周期、重置卡和登录提醒会显示在这里。")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).frame(maxWidth: 242)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 168)
            }
            ForEach(days) { day in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(day.title(at: store.now, calendar: calendar)).fontWeight(.semibold)
                        Spacer()
                        if day.id == days.first?.id {
                            Text(ResetTimeZoneCatalog.displayTitle(for: store.calendarTimeZoneID))
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
                    VStack(spacing: 0) {
                        ForEach(day.rows) { row in
                            eventRow(row, calendar: calendar)
                            if row.id != day.rows.last?.id { Divider().padding(.leading, 39) }
                        }
                    }
                    .padding(.horizontal, 12)
                    .tokenSurface(padding: 0)
                }
            }
        }
        .tint(PanelStyle.tint)
        .onChange(of: store.isDemo) { _, _ in kind = nil; settings = false }
    }

    private func inboxMessage(_ event: QuotaInsightEvent, calendar: Calendar) -> String {
        if event.kind == .expiry, let date = event.deadline {
            return "重置卡将于 \(calendar.component(.month, from: date)) 月 \(calendar.component(.day, from: date)) 日 \(InsightDay.time(date, calendar: calendar)) 到期"
        }
        return store.storeInsights.insightMessage(event)
    }

    private func eventRow(_ row: QuotaInsightRow, calendar: Calendar) -> some View {
        let event = row.event
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: event.kind.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(event.kind.tint)
                .frame(width: 29, height: 29)
                .background(event.kind.tint.opacity(0.10), in: Circle())
                .accessibilityLabel(event.kind.title)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(inboxMessage(event, calendar: calendar))
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    Text(InsightDay.time(event.createdAt, calendar: calendar))
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                HStack(spacing: 5) {
                    Text(row.account.displayService).fontWeight(.medium)
                    Text("·")
                    Text(store.accountRegistry.accountIdentityLabel(row.account)).truncationMode(.middle)
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 11)
    }
}
