import AppKit
import XCTest
@testable import TokenBar

final class StandaloneWindowPolicyTests: XCTestCase {
    func testSmallScreensClampBothRequestedAndMinimumWindowSizes() {
        let screens = [CGSize(width: 360, height: 480), CGSize(width: 400, height: 900), CGSize(width: 1440, height: 480)]
        for screen in screens {
            for section in [DashboardSection.accounts, .calendar, .analysis] {
                let sizing = StandaloneWindowPolicy.sizing(section: section, available: screen)
                XCTAssertEqual(sizing.minimumFrameSize.width, min(440, screen.width - 40))
                XCTAssertEqual(sizing.minimumFrameSize.height, min(500, screen.height - 60))
                XCTAssertLessThanOrEqual(sizing.minimumFrameSize.width, sizing.contentSize.width)
                XCTAssertLessThanOrEqual(sizing.minimumFrameSize.height, sizing.contentSize.height)
                XCTAssertLessThanOrEqual(sizing.contentSize.width, screen.width - 40)
                XCTAssertLessThanOrEqual(sizing.contentSize.height, screen.height - 60)
            }
        }
    }

    func testRegularScreensKeepSectionTargetsAndOriginalMinimum() {
        for section in [DashboardSection.accounts, .calendar, .analysis] {
            let sizing = StandaloneWindowPolicy.sizing(section: section, available: CGSize(width: 1440, height: 900))
            XCTAssertEqual(sizing.contentSize, section == .accounts ? CGSize(width: 520, height: 720) : CGSize(width: 1020, height: 820))
            XCTAssertEqual(sizing.minimumFrameSize, CGSize(width: 440, height: 500))
            let laptop = StandaloneWindowPolicy.sizing(section: section, available: CGSize(width: 1024, height: 768))
            XCTAssertEqual(laptop.contentSize, CGSize(width: section == .accounts ? 520 : 984, height: 708))
            XCTAssertEqual(laptop.minimumFrameSize, CGSize(width: 440, height: 500))
        }
    }

    @MainActor
    func testOcclusionAndDeminiaturizeUseEffectiveVisibilityForPolling() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "StandalonePollingTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let workspace = GodWorkspace(directory: root, defaults: defaults, startTimers: false)
        defer {
            workspace.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let window = PollingWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        let delegate = TokenBarDelegate(cloud: workspace, standaloneWindow: window)
        let scheduler = workspace.store.refreshScheduler
        let direct = AccountConfig(provider: .claude, name: "Fixture", method: .localFile, location: "/fixture")
        XCTAssertTrue(window.isVisible)
        scheduler.setVisibility(window: true, refreshIfNeeded: false)
        (delegate as NSWindowDelegate).windowDidChangeOcclusionState?(
            Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertFalse(scheduler.windowVisible)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 60)
        window.exposed = true
        (delegate as NSWindowDelegate).windowDidChangeOcclusionState?(
            Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        XCTAssertTrue(scheduler.windowVisible)
        XCTAssertEqual(scheduler.pollingInterval(for: direct), 10)
        window.exposed = false
        delegate.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        XCTAssertFalse(scheduler.windowVisible, "Deminiaturizing alone does not establish visible occlusion state")
        window.exposed = true; window.minimized = true
        scheduler.setVisibility(window: true, refreshIfNeeded: false)
        delegate.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        XCTAssertFalse(scheduler.windowVisible)
        scheduler.setVisibility(window: true, refreshIfNeeded: false)
        delegate.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertFalse(scheduler.windowVisible)
    }

    func testOpeningVisibleWindowReusesContentToPreserveFrameAndPageState() {
        XCTAssertTrue(StandaloneWindowPolicy.reusesContent(isVisible: true, isMiniaturized: false))
    }

    func testOpeningMinimizedWindowReusesContentToPreserveFrameAndPageState() {
        for visible in [false, true] {
            XCTAssertTrue(StandaloneWindowPolicy.reusesContent(isVisible: visible, isMiniaturized: true))
        }
    }

    func testOpeningClosedWindowConfiguresContentFromPanelAgain() {
        XCTAssertFalse(StandaloneWindowPolicy.reusesContent(isVisible: false, isMiniaturized: false))
    }

    func testMinimizedWindowPausesCountdownsEvenBeforeOcclusionChanges() {
        XCTAssertTrue(StandaloneWindowPolicy.countdownsPaused(isVisible: true, isMiniaturized: true, occlusionVisible: true))
    }

    func testFullyOccludedWindowPausesCountdownsWhileStillOpen() {
        XCTAssertTrue(StandaloneWindowPolicy.countdownsPaused(isVisible: true, isMiniaturized: false, occlusionVisible: false))
    }

    func testCountdownsResumeAfterWindowIsShownAgain() {
        let states: [(visible: Bool, minimized: Bool, occlusionVisible: Bool, paused: Bool)] = [
            (true, false, true, false),
            (true, true, true, true),
            (true, false, true, false),
            (true, false, false, true),
            (true, false, true, false),
            (false, false, true, true),
            (true, false, true, false)
        ]
        for state in states {
            XCTAssertEqual(StandaloneWindowPolicy.countdownsPaused(isVisible: state.visible,
                isMiniaturized: state.minimized, occlusionVisible: state.occlusionVisible), state.paused)
        }
    }
}

@MainActor
private final class PollingWindow: NSWindow {
    var exposed = false
    var minimized = false
    override var isVisible: Bool { true }
    override var isMiniaturized: Bool { minimized }
    override var occlusionState: NSWindow.OcclusionState { exposed ? [.visible] : [] }
}
