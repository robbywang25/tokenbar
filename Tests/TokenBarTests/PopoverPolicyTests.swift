import XCTest
@testable import TokenBar

final class PopoverPolicyTests: XCTestCase {
    func testExplicitLaunchWaitsForTheRealMenuAnchorOrUsesTheWindow() {
        let screen = CGRect(x: -1440, y: -120, width: 1440, height: 900)
        let anchor = CGRect(x: -200, y: 752, width: 57, height: 28)
        XCTAssertEqual(LaunchDashboard.destination(visible: true, anchor: anchor, screen: nil, timedOut: false), .wait)
        XCTAssertEqual(LaunchDashboard.destination(visible: true, anchor: .zero, screen: screen, timedOut: false), .wait)
        XCTAssertEqual(LaunchDashboard.destination(visible: false, anchor: anchor, screen: screen, timedOut: false), .wait)
        XCTAssertEqual(LaunchDashboard.destination(visible: true, anchor: anchor, screen: screen, timedOut: false), .popover)
        XCTAssertEqual(LaunchDashboard.destination(visible: true, anchor: anchor.offsetBy(dx: 2000, dy: 0), screen: screen, timedOut: true), .window)
        XCTAssertEqual(LaunchDashboard.destination(visible: true, anchor: nil, screen: nil, timedOut: true), .window)
    }

    func testFocusLossTruthTable() {
        let cases: [(signingInWithCode: Bool, exporting: Bool, dismisses: Bool)] = [
            (false, false, true),
            (true, false, false),
            (false, true, false),
            (true, true, false)
        ]
        for value in cases {
            XCTAssertEqual(PopoverPolicy(signingInWithCode: value.signingInWithCode,
                                        fileExporterPresented: value.exporting).dismissesOnFocusLoss,
                           value.dismisses)
        }
    }
}
