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
        let cliArgs = Array(CommandLine.arguments.dropFirst())
        if cliArgs.first == "mcp" || cliArgs.contains("--mcp-stdio") {
            let serverArgs = cliArgs.first == "mcp"
                ? Array(cliArgs.dropFirst())
                : cliArgs.filter { $0 != "--mcp-stdio" }
            exit(TokenBarMCPServer.runCLI(arguments: serverArgs))
        }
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
final class TokenBarDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var standaloneWindow: NSWindow?
    private let standalonePanel = DashboardPanelState()
    private let cloud: GodWorkspace
    private var store: AppStore { cloud.store }
    private var observation: AnyCancellable?
    private let expiryNotice = ExpiryNoticeController()
    private lazy var widgetPublisher = WidgetSnapshotPublisher(currentMaxPollInterval: { [weak self] snapshot in
        guard let store = self?.store else { return 60 }
        let ids = Set(snapshot.accounts.map(\.id))
        return store.accounts.filter { $0.enabled && ids.contains($0.id) }.map { account in
            let connection = store.snapshotSources.first { $0.id == account.snapshotSourceID }?.connection ?? account
            return store.refreshScheduler.pollingInterval(for: connection)
        }.max() ?? store.refreshSeconds
    })
    private let panel = DashboardPanelState()
    private var policyObservation: AnyCancellable?
    private var popoverPolicy = PopoverPolicy(signingInWithCode: false, fileExporterPresented: false)
    private var statusInteraction = StatusItemInteraction()
    private var launchDashboard: Task<Void, Never>?
    private var installedStatusState: (segments: [MenuBarTitle.Segment], accessibilityTitle: String, toolTip: String)?

    init(cloud: GodWorkspace? = nil, standaloneWindow: NSWindow? = nil) {
        self.cloud = cloud ?? GodWorkspace(startInDemo: CommandLine.arguments.contains("--demo"))
        self.standaloneWindow = standaloneWindow
        super.init()
    }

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
        panel.onOpenStandaloneWindow = { [weak self] section in
            self?.openStandaloneWindow(section: section)
        }
        expiryNotice.onSelect = { [weak self] in
            guard let self else { return }
            if let window = self.standaloneWindow, window.isVisible {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            } else if !self.popover.isShown {
                self.togglePopover()
            }
        }
        popover.delegate = self
        popover.animates = true
        updateAvailableScreenSize()
        setPopoverSize(panel.section.panelSize(available: panel.availableScreenSize))
        popover.contentViewController = NSHostingController(rootView: GodDashboardRoot(cloud: cloud, panel: panel) { [weak self] size in
            self?.setPopoverSize(size)
        })
        policyObservation = Publishers.CombineLatest4(
            cloud.authentication.$isSigningIn,
            cloud.authentication.$userCode,
            store.$isPresentingFileExporter,
            panel.$isPinned
        )
        .map { signingIn, code, exporting, pinned in
            PopoverPolicy(signingInWithCode: signingIn && !(code ?? "").isEmpty, fileExporterPresented: exporting, pinned: pinned)
        }
        .removeDuplicates()
        .sink { [weak self] policy in
            self?.popoverPolicy = policy
            self?.popover.behavior = policy.dismissesOnFocusLoss ? .transient : .applicationDefined
        }
        observeStore(store)
        if CommandLine.arguments.contains("--show") {
            launchDashboard = Task { [weak self] in await self?.showWhenPositioned() }
        }
        Task {
            if !store.isDemo {
                if CommandLine.arguments.contains("--connect-local") { await store.accountRegistry.connectLocalAccounts() }
                else { await store.refreshScheduler.refresh() }
            }
        }
    }

    private func showWhenPositioned() async {
        defer { launchDashboard = nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !Task.isCancelled, !popover.isShown, standaloneWindow?.isVisible != true {
            let window = statusItem.button?.window
            let destination = LaunchDashboard.destination(visible: window?.isVisible == true,
                anchor: window?.frame, screen: window?.screen?.frame, timedOut: ContinuousClock.now >= deadline)
            switch destination {
            case .wait:
                do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
            case .popover: togglePopover(); return
            case .window: openStandaloneWindow(section: panel.section); return
            }
        }
    }

    private func observeStore(_ store: AppStore) {
        store.onWidgetSnapshotChange = { [weak self] snapshot in self?.widgetPublisher.submit(snapshot) }
        store.publishWidgetSnapshot()
        refreshStatusItemIfNeeded()
        observation = store.objectWillChange
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                self.refreshStatusItemIfNeeded()
                self.showExpiryNoticeIfNeeded()
            }
    }

    private func refreshStatusItemIfNeeded() {
        guard let button = statusItem.button else { return }
        let snapshot = store.menuBarPresenter.statusItemSnapshot()
        if installedStatusState?.segments != snapshot.title.segments ||
            installedStatusState?.accessibilityTitle != snapshot.accessibilityTitle {
            snapshot.title.install(on: button, accessibilityTitle: snapshot.accessibilityTitle)
        }
        if installedStatusState?.toolTip != snapshot.toolTip {
            button.toolTip = snapshot.toolTip
        }
        installedStatusState = (snapshot.title.segments, snapshot.accessibilityTitle, snapshot.toolTip)
    }

    private func updateAvailableScreenSize() {
        let size = statusItem.button?.window?.screen?.visibleFrame.size
            ?? NSScreen.main?.visibleFrame.size
            ?? CGSize(width: 1440, height: 900)
        if panel.availableScreenSize != size {
            panel.availableScreenSize = size
        }
    }

    private struct PresetMenuChoice {
        let id: UUID
        let generation: Int
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        launchDashboard?.cancel()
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
        let openWindow = NSMenuItem(title: "在独立窗口打开", action: #selector(openStandaloneFromMenu), keyEquivalent: "")
        openWindow.target = self
        menu.addItem(openWindow)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 TokenBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: StatusItemInteraction.menuAnchor(in: button), in: button)
    }

    @objc private func openStandaloneFromMenu() {
        openStandaloneWindow(section: panel.section)
    }

    @objc private func selectStatusPreset(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? PresetMenuChoice,
              choice.generation == store.profileGeneration, !store.isStopped else { return }
        store.menuPresetsController.select(id: choice.id)
    }

    func openStandaloneWindow(section: DashboardSection) {
        launchDashboard?.cancel()
        if popover.isShown { popover.close() }
        expiryNotice.dismissImmediately()
        if let existing = standaloneWindow,
           StandaloneWindowPolicy.reusesContent(isVisible: existing.isVisible, isMiniaturized: existing.isMiniaturized) {
            NSApp.activate(ignoringOtherApps: true)
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.makeKeyAndOrderFront(nil)
            updateStandaloneVisibility()
            return
        }
        let screenFrame = statusItem.button?.window?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        standalonePanel.availableScreenSize = screenFrame.size
        standalonePanel.section = section
        standalonePanel.expandedAccounts = panel.expandedAccounts
        standalonePanel.isVisible = true

        let sizing = StandaloneWindowPolicy.sizing(section: section, available: screenFrame.size)
        let desiredSize = sizing.contentSize

        if let existing = standaloneWindow {
            existing.contentViewController = NSHostingController(
                rootView: StandaloneDashboardWindowRoot(cloud: cloud, panel: standalonePanel, window: existing)
            )
            existing.minSize = sizing.minimumFrameSize
            existing.setContentSize(desiredSize)
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            updateStandaloneVisibility()
            return
        }

        let origin = NSPoint(
            x: screenFrame.midX - desiredSize.width / 2,
            y: screenFrame.midY - desiredSize.height / 2
        )
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: desiredSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TokenBar"
        window.minSize = sizing.minimumFrameSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: StandaloneDashboardWindowRoot(cloud: cloud, panel: standalonePanel, window: window)
        )
        standaloneWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        updateStandaloneVisibility()
    }

    private func updateStandaloneVisibility(closing: Bool = false) {
        guard let window = standaloneWindow else { return }
        store.refreshScheduler.setVisibility(window: !StandaloneWindowPolicy.countdownsPaused(
            isVisible: window.isVisible && !closing, isMiniaturized: window.isMiniaturized,
            occlusionVisible: window.occlusionState.contains(.visible)))
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard (notification.object as? NSWindow) === standaloneWindow else { return }
        updateStandaloneVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === standaloneWindow else { return }
        updateStandaloneVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === standaloneWindow else { return }
        updateStandaloneVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === standaloneWindow else { return }
        standalonePanel.isVisible = false
        updateStandaloneVisibility(closing: true)
        panel.section = standalonePanel.section
        panel.expandedAccounts = standalonePanel.expandedAccounts
    }

    @objc private func togglePopover() {
        launchDashboard?.cancel()
        guard let button = statusItem.button else { return }
        if popover.isShown {
            // An explicit toggle must close even while automatic dismissal is held.
            popover.close()
        } else {
            expiryNotice.dismissImmediately()
            updateAvailableScreenSize()
            NSApp.activate(ignoringOtherApps: true)
            panel.isVisible = true
            store.refreshScheduler.setVisibility(panel: true)
            setPopoverSize(panel.section.panelSize(available: panel.availableScreenSize))
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if let window = popover.contentViewController?.view.window {
                window.makeKey()
                // Opening the panel is not keyboard navigation. Start with the
                // window itself focused, and let Tab enter the normal key loop.
                window.makeFirstResponder(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { launchDashboard?.cancel(); cloud.stop() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == "tokenbar" && $0.host == "dashboard" }),
              statusItem != nil else { return }
        if let window = standaloneWindow, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else if !popover.isShown {
            togglePopover()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        popoverPolicy.dismissesOnFocusLoss
    }

    func popoverDidClose(_ notification: Notification) {
        // Unmount the dashboard once the close animation finishes; the hidden
        // hosting view would otherwise keep rendering every second.
        panel.isVisible = false
        store.refreshScheduler.setVisibility(panel: false)
        showExpiryNoticeIfNeeded()
    }

    private func setPopoverSize(_ size: CGSize) {
        guard popover.contentSize != size else { return }
        popover.contentSize = size
    }

    private func showExpiryNoticeIfNeeded() {
        guard !popover.isShown, standaloneWindow?.isVisible != true, !expiryNotice.isVisible, store.storeInsights.passiveNoticesAllowed,
              let button = statusItem?.button, let window = button.window,
              let screen = window.screen else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        if let notice = store.storeInsights.takeNextNotice() {
            if let expiry = notice.expiry { expiryNotice.show(expiry, below: rect, on: screen) }
            else { expiryNotice.show(title: notice.title, message: notice.message, below: rect, on: screen) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let window = standaloneWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
        } else if !popover.isShown {
            togglePopover()
        }
        return false
    }
}

private struct StandaloneDashboardWindowRoot: View {
    @ObservedObject var cloud: GodWorkspace
    @ObservedObject var panel: DashboardPanelState
    let window: NSWindow
    @State private var countdownsPaused = true

    private func updateCountdowns() {
        countdownsPaused = StandaloneWindowPolicy.countdownsPaused(
            isVisible: window.isVisible, isMiniaturized: window.isMiniaturized,
            occlusionVisible: window.occlusionState.contains(.visible)
        )
    }

    var body: some View {
        if panel.isVisible {
            GeometryReader { geometry in
                DashboardView(
                    store: cloud.store,
                    cloud: cloud,
                    panel: panel,
                    initialSection: panel.section,
                    fillsWindow: true
                )
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .environment(\.dashboardCountdownsPaused, countdownsPaused)
            .onAppear { updateCountdowns() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: window)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification, object: window),
                       NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification, object: window))) { _ in
                updateCountdowns()
            }
        } else {
            Color.clear
        }
    }
}
