import AppKit
import SwiftUI
import Combine

struct StatusItemInteraction {
    private var lastMouseEvent: NSEvent?

    mutating func opensMenu(for event: NSEvent?, windowNumber: Int?) -> Bool {
        guard let event, event.type == .leftMouseUp || event.type == .rightMouseUp else { return false }
        defer { lastMouseEvent = event }
        // AXPress can retain the last dispatched mouse event in currentEvent.
        guard event !== lastMouseEvent, let windowNumber, event.windowNumber == windowNumber else { return false }
        return event.type == .rightMouseUp || event.modifierFlags.contains(.control)
    }

    @MainActor static func menuAnchor(in view: NSView) -> NSPoint {
        NSPoint(x: view.bounds.minX, y: view.isFlipped ? view.bounds.maxY : view.bounds.minY)
    }
}

@main
enum TokenBarMain {
    @MainActor private static var retainedDelegate: TokenBarDelegate?
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = TokenBarDelegate()
        retainedDelegate = delegate
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class TokenBarDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let cloud = GodWorkspace()
    private var store: AppStore { cloud.store }
    private var observation: AnyCancellable?
    private let expiryNotice = ExpiryNoticeController()
    private let widgetPublisher = WidgetSnapshotPublisher()
    private let panel = DashboardPanelState()
    private var policyObservation: AnyCancellable?
    private var popoverPolicy = PopoverPolicy(signingInWithCode: false, fileExporterPresented: false)
    private var statusInteraction = StatusItemInteraction()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = nil
            button.imagePosition = .noImage
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.title = "—"
            button.toolTip = "查看所有 Agent 额度"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityIdentifier("tokenbar.status")
        }
        popover.delegate = self
        popover.animates = true
        setPopoverSize(panel.section.panelSize())
        popover.contentViewController = NSHostingController(rootView: GodDashboardRoot(cloud: cloud, panel: panel) { [weak self] size in
            self?.setPopoverSize(size)
        })
        policyObservation = Publishers.CombineLatest3(cloud.authentication.$isSigningIn, cloud.authentication.$userCode,
                                                       store.$isPresentingFileExporter)
            .map { signingIn, code, exporting in
                PopoverPolicy(signingInWithCode: signingIn && !(code ?? "").isEmpty, fileExporterPresented: exporting)
            }
            .removeDuplicates()
            .sink { [weak self] policy in
                self?.popoverPolicy = policy
                self?.popover.behavior = policy.dismissesOnFocusLoss ? .transient : .applicationDefined
            }
        observeStore(store)
        Task {
            if CommandLine.arguments.contains("--demo") { store.loadDemo() }
            else if CommandLine.arguments.contains("--connect-local") { await store.connectLocalAccounts() }
            else { await store.refresh() }
            if CommandLine.arguments.contains("--show"), !popover.isShown { togglePopover() }
        }
    }

    private func observeStore(_ store: AppStore) {
        store.onWidgetSnapshotChange = { [weak self] snapshot in self?.widgetPublisher.submit(snapshot) }
        store.publishWidgetSnapshot()
        if let button = statusItem.button { store.menuBarTitle.install(on: button, accessibilityTitle: store.menuTitle) }
        statusItem.button?.toolTip = store.menuTooltip
        observation = store.objectWillChange
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                if let button = self.statusItem.button { self.store.menuBarTitle.install(on: button, accessibilityTitle: self.store.menuTitle) }
                self.statusItem.button?.toolTip = self.store.menuTooltip
                self.showExpiryNoticeIfNeeded()
            }
    }

    private struct PresetMenuChoice {
        let id: UUID
        let generation: Int
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if statusInteraction.opensMenu(for: NSApp.currentEvent, windowNumber: sender.window?.windowNumber) {
            showStatusMenu(on: sender)
        } else { togglePopover() }
    }

    private func showStatusMenu(on button: NSStatusBarButton) {
        if popover.isShown { popover.close() }
        expiryNotice.dismissImmediately()
        let menu = NSMenu()
        for preset in store.menuPresets {
            let item = NSMenuItem(title: preset.name, action: #selector(selectStatusPreset(_:)), keyEquivalent: "")
            item.target = self
            item.state = store.activeMenuPresetID == preset.id ? .on : .off
            item.representedObject = PresetMenuChoice(id: preset.id, generation: store.profileGeneration)
            menu.addItem(item)
        }
        if !store.menuPresets.isEmpty { menu.addItem(.separator()) }
        let quit = NSMenuItem(title: "退出 TokenBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: StatusItemInteraction.menuAnchor(in: button), in: button)
    }

    @objc private func selectStatusPreset(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? PresetMenuChoice,
              choice.generation == store.profileGeneration, !store.isStopped else { return }
        store.selectMenuPreset(id: choice.id)
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            // An explicit toggle must close even while automatic dismissal is held.
            popover.close()
        } else {
            expiryNotice.dismissImmediately()
            NSApp.activate(ignoringOtherApps: true)
            panel.isVisible = true
            setPopoverSize(panel.section.panelSize())
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if let window = popover.contentViewController?.view.window {
                window.makeKey()
                // Opening the panel is not keyboard navigation. Start with the
                // window itself focused, and let Tab enter the normal key loop.
                window.makeFirstResponder(nil)
            }
            let generation = store.profileGeneration
            Task {
                guard store.profileGeneration == generation, !store.isStopped else { return }
                await store.refresh()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == "tokenbar" && $0.host == "dashboard" }),
              statusItem != nil else { return }
        if !popover.isShown { togglePopover() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        popoverPolicy.dismissesOnFocusLoss
    }

    func popoverDidClose(_ notification: Notification) {
        // Unmount the dashboard once the close animation finishes; the hidden
        // hosting view would otherwise keep rendering every second.
        panel.isVisible = false
        showExpiryNoticeIfNeeded()
    }

    private func setPopoverSize(_ size: CGSize) {
        guard popover.contentSize != size else { return }
        popover.contentSize = size
    }

    private func showExpiryNoticeIfNeeded() {
        guard !popover.isShown, !expiryNotice.isVisible, store.passiveNoticesAllowed,
              let button = statusItem?.button, let window = button.window,
              let screen = window.screen else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        if let notice = store.takeNextNotice() {
            if let expiry = notice.expiry { expiryNotice.show(expiry, below: rect, on: screen) }
            else { expiryNotice.show(title: notice.title, message: notice.message, below: rect, on: screen) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popover.isShown { togglePopover() }
        return false
    }
}
