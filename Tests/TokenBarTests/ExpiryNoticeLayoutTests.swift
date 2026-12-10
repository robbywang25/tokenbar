import AppKit
import SwiftUI
import XCTest
@testable import TokenBar

final class ExpiryNoticeLayoutTests: XCTestCase {
    @MainActor
    func testNativeNoticeMeasuresWrappedContentAtTheAvailableWidth() {
        let notice = ExpiryNotice(id: "synthetic", accountName: String(repeating: "测试账号名称", count: 12),
                                  serviceLabel: "合成服务", windowLabel: "每周额度", remainingPercent: 12.5,
                                  resetsAt: Date().addingTimeInterval(3600))
        var heights: [CGFloat] = []
        for availableWidth: CGFloat in [1440, 220, 180] {
            let screen = NSRect(x: -500, y: 0, width: availableWidth, height: 900)
            let width = min(318, availableWidth - 24)
            let host = ExpiryNoticeController.makeHost(AnyView(ExpiryNoticeView(notice: notice)), width: width)
            host.layoutSubtreeIfNeeded()
            let measured = host.fittingSize
            XCTAssertEqual(measured.width, width, accuracy: 0.5)
            XCTAssertTrue(measured.height.isFinite)
            let frame = ExpiryNoticeLayout.frame(below: NSRect(x: screen.midX, y: 900, width: 24, height: 24),
                                                 in: screen, measuredHeight: measured.height)
            XCTAssertGreaterThanOrEqual(frame.height, measured.height)
            host.setFrameSize(frame.size)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize, measured, "Final placement must use the same width as measurement.")
            heights.append(measured.height)
        }
        XCTAssertGreaterThan(heights[2], heights[0], "A narrow notice must measure its additional wrapped lines.")
    }

    func testNormalScreenKeepsPreferredWidthAndClampsAnchorsAtBothEdges() {
        let screen = NSRect(x: -1440, y: 40, width: 1440, height: 860)
        for x: CGFloat in [-1600, -1440, -720, 0, 200] {
            let anchor = NSRect(x: x, y: 900, width: 24, height: 24)
            let frame = ExpiryNoticeLayout.frame(below: anchor, in: screen, measuredHeight: 90.2)
            XCTAssertEqual(frame.width, 318)
            XCTAssertEqual(frame.height, 91)
            XCTAssertGreaterThanOrEqual(frame.minX, screen.minX + 12)
            XCTAssertLessThanOrEqual(frame.maxX, screen.maxX - 12)
            XCTAssertEqual(frame.maxY, anchor.minY - 6)
        }
        let centered = ExpiryNoticeLayout.frame(below: NSRect(x: -732, y: 900, width: 24, height: 24),
                                                in: screen, measuredHeight: 10)
        XCTAssertEqual(centered.midX, -720)
        XCTAssertEqual(centered.height, 72)
    }

    func testNarrowVisibleRegionsKeepBothHorizontalEdgesOnScreen() {
        for width: CGFloat in [0, 10, 24, 60, 180, 300, 341, 342] {
            let screen = NSRect(x: -500, y: 40, width: width, height: 860)
            for x in [screen.minX - 100, screen.midX, screen.maxX + 100] {
                let frame = ExpiryNoticeLayout.frame(below: NSRect(x: x, y: 900, width: 24, height: 24),
                                                     in: screen, measuredHeight: 110)
                XCTAssertGreaterThanOrEqual(frame.width, 0)
                XCTAssertLessThanOrEqual(frame.width, 318)
                XCTAssertGreaterThanOrEqual(frame.minX, screen.minX)
                XCTAssertLessThanOrEqual(frame.maxX, screen.maxX)
                if width >= 24 {
                    XCTAssertEqual(frame.width, min(318, width - 24))
                }
            }
        }
    }

    func testWrappedContentHeightIsNotClippedAtTheOldMaximum() {
        let screen = NSRect(x: 0, y: 0, width: 180, height: 900)
        let frame = ExpiryNoticeLayout.frame(below: NSRect(x: 80, y: 900, width: 24, height: 24),
                                             in: screen, measuredHeight: 213.25)
        XCTAssertEqual(frame.height, 214)
        XCTAssertGreaterThanOrEqual(frame.height, 213.25)
    }
}
