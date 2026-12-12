import Foundation

struct MenuPreset: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var selection: [String]

    init(id: UUID = UUID(), name: String, selection: [String]) {
        self.id = id
        self.name = name
        self.selection = Array(Set(selection)).sorted()
    }
}

struct MenuPresetState: Codable, Equatable {
    var presets: [MenuPreset]
    var activeID: UUID?

    static let maximumPresetCount = 100
    static let maximumSelectionCount = 1_950

    func validate() throws {
        guard presets.count <= Self.maximumPresetCount, Set(presets.map(\.id)).count == presets.count,
              activeID == nil || presets.contains(where: { $0.id == activeID }),
              presets.allSatisfy({ preset in
                  let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
                  return preset.name == name && !name.isEmpty && name.count <= 80 &&
                      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
                      preset.selection.count <= Self.maximumSelectionCount && preset.selection.allSatisfy { !$0.isEmpty && $0.utf8.count <= 8_192 }
              }) else { throw PersistenceError.invalidFile }
    }

    static let file = PersistenceFile<MenuPresetState>(name: "menu-presets.json", maximumBytes: 1_048_576,
        schemaVersion: 1, validate: { try $0.validate() })
}

@MainActor
final class MenuPresetsController {
    unowned let store: AppStore
    private var readFailed = false
    private(set) var isAwaitingSeed = false
    private(set) var waitingForInitialCloudApply = false
    init(store: AppStore) { self.store = store }

    func requireReadable() throws {
        guard !readFailed else { throw PersistenceError.unreadable }
    }

    var state: MenuPresetState { MenuPresetState(presets: store.menuPresets, activeID: store.activeMenuPresetID) }
    var active: MenuPreset? { store.menuPresets.first { $0.id == store.activeMenuPresetID } }
    var isModified: Bool {
        // A nil selection follows the first eligible metric. Losing that
        // metric to a disabled account is not a user edit to the preset.
        guard store.menuQuotaSelection != nil, let active else { return false }
        return store.menuBarPresenter.effectiveMenuSelection != MenuPresetsSync.resolvedSelection(active.selection, store: store)
    }

    func prepareForProfileLoad() {
        isAwaitingSeed = false
        store.menuPresets = []; store.activeMenuPresetID = nil
    }

    func load(waitForCloud: Bool = false) {
        readFailed = false
        isAwaitingSeed = false
        waitingForInitialCloudApply = waitForCloud
        store.menuPresets = []; store.activeMenuPresetID = nil
        switch store.persistence.load(MenuPresetState.file) {
        case .loaded(let saved):
            var retained = saved
            for index in retained.presets.indices {
                retained.presets[index].selection = MenuPresetsSync.retainedSelection(retained.presets[index].selection, store: store)
            }
            install(retained)
            store.clearIssue(.menuPresetsUnreadable)
            if retained != saved { persist() }
        case .missing:
            isAwaitingSeed = true
            store.clearIssue(.menuPresetsUnreadable)
            seedIfNeeded()
        case .unreadable:
            readFailed = true
            store.setIssue(.menuPresetsUnreadable, "菜单组合未能读取，原文件已保留。")
        }
    }

    func completeInitialCloudApply() {
        waitingForInitialCloudApply = false
        seedIfNeeded()
    }

    func seedIfNeeded() {
        guard isAwaitingSeed, !waitingForInitialCloudApply, !store.isDemo, !readFailed else { return }
        let selection = store.menuBarPresenter.effectiveMenuSelection
        guard !selection.isEmpty else { return }
        let retained = MenuPresetsSync.retainedSelection(selection.sorted(), store: store)
        let work = MenuPreset(name: "工作", selection: retained)
        let previous = state
        install(MenuPresetState(presets: [work, MenuPreset(name: "生活", selection: retained)], activeID: work.id))
        guard persist() else { install(previous); return }
        isAwaitingSeed = false
        store.onSavedStateChange?()
    }

    private func install(_ state: MenuPresetState) {
        store.menuPresets = state.presets
        store.activeMenuPresetID = state.activeID
    }

    @discardableResult
    private func persist() -> Bool {
        guard !store.isDemo else { return true }
        guard !readFailed else { return false }
        do {
            try store.persistence.save(state, to: MenuPresetState.file)
            store.clearIssue(.menuPresetsWriteFailed)
            return true
        } catch {
            store.setIssue(.menuPresetsWriteFailed, "菜单组合未能保存到本机。")
            return false
        }
    }

    private func update(_ next: MenuPresetState) {
        guard !readFailed else { return }
        do {
            try next.validate()
        } catch {
            let message: String
            if next.presets.count > MenuPresetState.maximumPresetCount {
                message = "菜单组合最多 100 个，请先删除一个组合再新建。"
            } else if next.presets.contains(where: { $0.selection.count > MenuPresetState.maximumSelectionCount }) {
                message = "每个菜单组合最多 1,950 个选项，请减少选中的指标后重试。"
            } else {
                message = "菜单组合未能保存，请检查名称和选项后重试。"
            }
            store.setIssue(.menuPresetsWriteFailed, message)
            return
        }
        let previous = state
        install(next)
        guard persist() else { install(previous); return }
        store.clearIssue(.menuPresetsWriteFailed)
        isAwaitingSeed = false
        if !store.isDemo { store.onSavedStateChange?() }
    }

    func create(name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = MenuPreset(name: name, selection: MenuPresetsSync.retainedSelection(store.menuBarPresenter.effectiveMenuSelection.sorted(), store: store))
        update(MenuPresetState(presets: store.menuPresets + [preset], activeID: preset.id))
    }

    func rename(id: UUID, name: String) {
        var next = state
        guard let index = next.presets.firstIndex(where: { $0.id == id }) else { return }
        next.presets[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        update(next)
    }

    func delete(id: UUID) {
        var next = state
        next.presets.removeAll { $0.id == id }
        if next.activeID == id { next.activeID = nil }
        update(next)
    }

    func select(id: UUID) {
        guard let preset = store.menuPresets.first(where: { $0.id == id }), !readFailed else { return }
        let previous = state
        store.activeMenuPresetID = id
        guard persist() else { install(previous); return }
        store.menuQuotaSelection = MenuPresetsSync.resolvedSelection(preset.selection, store: store)
        // Preserve unavailable selections; catalog availability only controls rendering.
        store.menuBarPresenter.rememberMenuChoices()
        store.publishWidgetSnapshot()
    }

    func saveActive() {
        guard store.menuQuotaSelection != nil else { return }
        var next = state
        guard let index = next.presets.firstIndex(where: { $0.id == next.activeID }) else { return }
        next.presets[index].selection = MenuPresetsSync.retainedSelection(store.menuBarPresenter.effectiveMenuSelection.sorted(), store: store)
        update(next)
    }

    func replaceFromSync(_ next: MenuPresetState) throws {
        try next.validate()
        guard !readFailed else { throw PersistenceError.unreadable }
        if !store.isDemo { try store.persistence.save(next, to: MenuPresetState.file) }
        install(next)
        isAwaitingSeed = false
        store.clearIssue(.menuPresetsWriteFailed)
    }
}
