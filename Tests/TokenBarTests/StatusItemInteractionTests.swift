import AppKit
import XCTest
@testable import TokenBar

final class StatusItemInteractionTests: XCTestCase {
    @MainActor
    func testContextMenuOnlyUsesMouseClicksFromTheStatusWindow() throws {
        var interaction = StatusItemInteraction()
        let voiceOver = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.control, .option], timestamp: 1, windowNumber: 42,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        XCTAssertFalse(interaction.opensMenu(for: voiceOver, windowNumber: 42))
        XCTAssertFalse(interaction.opensMenu(for: nil, windowNumber: 42))
        XCTAssertFalse(interaction.opensMenu(for: try mouse(.leftMouseUp), windowNumber: 42))
        XCTAssertTrue(interaction.opensMenu(for: try mouse(.leftMouseUp, flags: .control), windowNumber: 42))
        XCTAssertTrue(interaction.opensMenu(for: try mouse(.rightMouseUp), windowNumber: 42))
        XCTAssertFalse(interaction.opensMenu(for: try mouse(.rightMouseUp, window: 7), windowNumber: 42))
        XCTAssertFalse(interaction.opensMenu(for: try mouse(.rightMouseUp), windowNumber: nil))
    }

    @MainActor
    func testAccessibilityPressCannotReuseThePreviousMouseAction() throws {
        var interaction = StatusItemInteraction()
        for event in [try mouse(.rightMouseUp), try mouse(.leftMouseUp, flags: .control)] {
            XCTAssertTrue(interaction.opensMenu(for: event, windowNumber: 42))
            XCTAssertFalse(interaction.opensMenu(for: event, windowNumber: 42),
                           "AXPress with the retained currentEvent must toggle the dashboard.")
        }
        XCTAssertTrue(interaction.opensMenu(for: try mouse(.rightMouseUp), windowNumber: 42),
                      "A subsequent real click is a new event and still opens the menu.")
    }

    @MainActor
    func testContextMenuAnchorsAtBottomOfFlippedAndUnflippedViews() {
        for view in [NSView(), FlippedStatusTestView()] {
            view.frame = NSRect(x: 0, y: 0, width: 40, height: 22)
            view.bounds = NSRect(x: 5, y: 7, width: 40, height: 22)
            XCTAssertEqual(StatusItemInteraction.menuAnchor(in: view),
                           NSPoint(x: 5, y: view.isFlipped ? 29 : 7))
        }
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = [], window: Int = 42) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags,
            timestamp: 1, windowNumber: window, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
    }
}

private final class FlippedStatusTestView: NSView {
    override var isFlipped: Bool { true }
}
