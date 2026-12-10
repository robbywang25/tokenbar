import Foundation
import XCTest

final class WidgetEmptyStateTests: XCTestCase {
    func testEmptySnapshotOffersAccountStatusWithoutAssumingNoAccountsAreConnected() throws {
        // The extension is built outside SwiftPM. Assert its actual visible copy,
        // rather than adding a duplicate string to a test-only shared model.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("WidgetExtension/TokenBarWidgetView.swift"))
        let start = try XCTUnwrap(source.range(of: "private var emptyState:"))
        let end = try XCTUnwrap(source.range(of: "private var heading:", range: start.upperBound..<source.endIndex))
        let emptyState = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(emptyState.contains(#"Text("打开 TokenBar\n查看账号状态")"#))
        XCTAssertFalse(emptyState.contains("接入账号"), "An empty snapshot can also mean an unreadable or invalid snapshot.")
        XCTAssertTrue(emptyState.contains(".accessibilityElement(children: .combine)"))
    }
}
