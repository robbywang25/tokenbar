import SwiftUI

/// Preset drafts belong to the current window and disappear when profiles change.
struct DashboardAccountToolbar: View {
    @ObservedObject var store: AppStore
    let generation: Int
    @Binding var accountSearch: String?
    @State private var showingPresetName = false
    @State private var presetName = ""
    @State private var editingPresetID: UUID?
    @State private var deletingPresetID: UUID?
    @State private var showingPresetDeletion = false

    var body: some View {
        if accountSearch != nil {
            // AppKit may read the field once more while dismissing its editor.
            DashboardAccountSearch(query: Binding(get: { accountSearch ?? "" }, set: { value in
                if accountSearch != nil { accountSearch = value }
            })) { accountSearch = nil }
        } else {
            presetSwitcher
        }
    }

    private var presetSwitcher: some View {
        let active = store.menuPresetsController.active
        let modified = store.menuPresetsController.isModified
        return HStack(spacing: 8) {
            Menu {
                ForEach(store.menuPresets) { preset in
                    Button {
                        guard store.profileGeneration == generation, !store.isStopped else { return }
                        store.menuPresetsController.select(id: preset.id)
                    } label: {
                        if store.activeMenuPresetID == preset.id {
                            Label(preset.name, systemImage: "checkmark")
                        } else { Text(preset.name) }
                    }
                }
                if !store.menuPresets.isEmpty { Divider() }
                Menu("管理组合…") {
                    Button("新建组合") {
                        editingPresetID = nil
                        presetName = ""
                        showingPresetName = true
                    }
                    if modified, let active {
                        Button("放弃未保存修改") {
                            guard store.profileGeneration == generation, !store.isStopped else { return }
                            store.menuPresetsController.select(id: active.id)
                        }
                    }
                    if let active {
                        Divider()
                        Button("重命名「\(active.name)」") {
                            editingPresetID = active.id
                            presetName = active.name
                            showingPresetName = true
                        }
                        Button("删除「\(active.name)」", role: .destructive) {
                            deletingPresetID = active.id
                            showingPresetDeletion = true
                        }
                    }
                    let others = store.menuPresets.filter { $0.id != store.activeMenuPresetID }
                    if !others.isEmpty {
                        Divider()
                        ForEach(others) { preset in
                            Menu(preset.name) {
                                Button("重命名…") {
                                    editingPresetID = preset.id
                                    presetName = preset.name
                                    showingPresetName = true
                                }
                                Button("删除…", role: .destructive) {
                                    deletingPresetID = preset.id
                                    showingPresetDeletion = true
                                }
                            }
                        }
                    }
                }
            } label: {
                Label((active?.name ?? "菜单栏组合") + (modified ? " • 已修改" : ""), systemImage: "menubar.rectangle")
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("菜单栏组合")
            .accessibilityValue((active?.name ?? "未选择") + (modified ? "，已修改" : ""))
            Spacer(minLength: 0)
            if modified, let active {
                Button("保存到\(active.name)") {
                    guard store.profileGeneration == generation, !store.isStopped else { return }
                    store.menuPresetsController.saveActive()
                }
                .lineLimit(1)
            }
            if store.accounts.contains(where: \.enabled) {
                Button { accountSearch = "" } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                        Text("搜索账号")
                        Spacer(minLength: 8)
                        Text("⌘F").font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .padding(.horizontal, 8).frame(width: 138, height: 24)
                    .background(PanelStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("f")
                .accessibilityLabel("搜索账号").help("搜索账号 (⌘F)")
            }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .alert(editingPresetID == nil ? "新建组合" : "重命名组合", isPresented: $showingPresetName) {
            TextField("组合名称（最多 80 字）", text: $presetName)
            Button("取消", role: .cancel) { }
            Button("保存") {
                guard store.profileGeneration == generation, !store.isStopped else { return }
                let trimmed = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isValidPresetName(trimmed, editingID: editingPresetID) else { return }
                if let id = editingPresetID { store.menuPresetsController.rename(id: id, name: trimmed) }
                else { store.menuPresetsController.create(name: trimmed) }
            }
            .disabled(!isValidPresetName(presetName.trimmingCharacters(in: .whitespacesAndNewlines), editingID: editingPresetID))
        }
        .confirmationDialog("删除组合？", isPresented: $showingPresetDeletion, titleVisibility: .visible) {
            Button("删除组合", role: .destructive) {
                guard store.profileGeneration == generation, !store.isStopped,
                      let id = deletingPresetID else { return }
                store.menuPresetsController.delete(id: id)
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("当前菜单栏选择会保留。")
        }
    }

    private func isValidPresetName(_ trimmed: String, editingID: UUID?) -> Bool {
        guard !trimmed.isEmpty, trimmed.count <= 80,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return !store.menuPresets.contains { $0.id != editingID && $0.name == trimmed }
    }
}

/// Lives in the preset row while searching, so results keep the full list height.
private struct DashboardAccountSearch: View {
    @Binding var query: String
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("邮箱、服务商或套餐", text: $query)
                .textFieldStyle(.plain)
                .accessibilityLabel("搜索账号")
                .focused($focused)
                .onAppear { focused = true }
                .onExitCommand(perform: close)
            Button("取消", action: close)
                .buttonStyle(.borderless)
                .accessibilityLabel("取消搜索")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 36)
    }
}
