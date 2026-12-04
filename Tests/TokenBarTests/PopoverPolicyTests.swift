import XCTest
@testable import TokenBar

final class PopoverPolicyTests: XCTestCase {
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
