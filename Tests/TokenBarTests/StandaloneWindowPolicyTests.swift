import XCTest
@testable import TokenBar

final class StandaloneWindowPolicyTests: XCTestCase {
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
