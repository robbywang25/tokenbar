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
                .foregroundStyle(isOn ? Color.white : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(isOn ? Color.accentColor : Color.primary.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(isOn ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("只看 Coding")
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
        .help("仅显示 Coding 类别账号")
    }
}

struct QuotaInsightsView: View {
    @ObservedObject var store: AppStore
    @State private var settings = false
    @State private var thresholds = "20, 10"
    @State private var expiryHours = 24
    @State private var error: String?
    private let generation: Int

    init(store: AppStore) {
        self.store = store
        self.generation = store.profileGeneration
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("提醒记录").font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    if !settings { loadDraft() }
                    settings.toggle()
                } label: {
                    Label("提醒设置", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.borderless)
                .accessibilityValue(settings ? "已展开" : "已收起")
            }
            if settings {
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text("余量阈值（%）"); TextField("20, 10", text: $thresholds).textFieldStyle(.roundedBorder) }
                    Picker("卡片到期前", selection: $expiryHours) {
                        ForEach([6, 12, 24, 48], id: \.self) { Text("\($0) 小时").tag($0) }
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                    Button("保存提醒设置", action: saveDraft)
                }
                .font(.system(size: 11)).padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            let events = store.storeInsights.visibleInsightEvents.reversed()
            let rows = QuotaInsightRow.make(events: Array(events), accounts: store.accounts)
            if events.isEmpty {
                Label("暂无提醒", systemImage: "bell")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 100)
            }
            ForEach(rows) { row in
                let event = row.event
                let account = row.account
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.storeInsights.insightMessage(event)).font(.subheadline.weight(.medium))
                    Text(store.accountRegistry.accountIdentityLabel(account) + " · " + account.displayService)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Text(event.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func loadDraft() {
        let value = store.insightPreferences
        thresholds = value.thresholds.map(String.init).joined(separator: ", ")
        expiryHours = value.expiryHours; error = nil
    }
    private func saveDraft() {
        guard store.profileGeneration == generation, !store.isStopped else { return }
        let parts = thresholds.components(separatedBy: CharacterSet(charactersIn: ",， ")).filter { !$0.isEmpty }
        let numbers = parts.compactMap(Int.init)
        guard !numbers.isEmpty, numbers.count == parts.count, numbers.count <= 5,
              numbers.allSatisfy({ (1...99).contains($0) }) else { error = "阈值填写 1–99 的整数，最多 5 个。"; return }
        var value = store.insightPreferences
        value.thresholds = numbers; value.expiryHours = expiryHours
        store.storeInsights.updateInsightPreferences(value); settings = false; error = nil
    }
}
