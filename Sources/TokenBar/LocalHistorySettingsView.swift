import SwiftUI

struct LocalHistorySettingsView: View {
    @ObservedObject var store: AppStore
    @State private var confirmClear = false

    var body: some View {
        let generation = store.profileGeneration
        VStack(alignment: .leading, spacing: 5) {
            Toggle("本机趋势记录", isOn: Binding(get: { store.localHistoryEnabled }, set: { value in
                if store.profileGeneration == generation { store.setLocalHistoryEnabled(value) }
            }))
                .disabled(store.localHistoryBlocked && !store.localHistoryEnabled)
            Text("记录已核实身份的 Codex 和 Claude 直连账号近 7 天的额度。仅保存在此 Mac，不增加请求。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if store.localHistory.series.count >= LocalQuotaHistory.limit {
                Text("已记录 \(LocalQuotaHistory.limit) 个额度窗口。旧记录过期或清除后，可继续记录新窗口。")
                    .font(.caption).foregroundStyle(PanelStyle.caution).fixedSize(horizontal: false, vertical: true)
            }
            if !store.localHistory.series.isEmpty {
                Button("清除本机趋势记录…") { confirmClear = true }
                    .buttonStyle(.link).font(.caption)
                    .confirmationDialog("清除此资料下的本机趋势记录？", isPresented: $confirmClear, titleVisibility: .visible) {
                        Button("清除记录", role: .destructive) {
                            if store.profileGeneration == generation { store.clearLocalHistory() }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("不影响账号、来源提供的趋势和重置日历。记录开启时，后续刷新将重新积累样本。")
                    }
            }
        }
    }
}
