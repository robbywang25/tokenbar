import AppKit
import SwiftUI
import XCTest
@testable import TokenBar

final class DemoTrendTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_155_200)

    private func fixture(elapsed: TimeInterval = 3 * 86_400) -> AccountReading {
        let window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 32.5,
                                 resetsAt: now.addingTimeInterval(86_400), startsAt: now.addingTimeInterval(-elapsed))
        return AccountReading(status: .connected, checkedAt: now.addingTimeInterval(90),
                              lastSuccessAt: now, windows: [window])
    }

    func testDemoAnchorsEveryRangeToTheObservedCycleAndExcludesGaps() throws {
        let reading = fixture()
        for range in QuotaHistoryRange.allCases {
            let projected = DemoTrend.project(reading, range: range)
            let window = projected.windows[0]
            let trend = try XCTUnwrap(window.usageTrend)
            XCTAssertEqual(trend.range, range)
            XCTAssertEqual(trend.to, now)
            XCTAssertEqual(trend.observedAt, reading.lastSuccessAt)
            XCTAssertEqual(trend.balancePoints.last?.remaining, window.remainingPercent)
            let start = try XCTUnwrap(window.startsAt)
            XCTAssertTrue(trend.balancePoints.allSatisfy { $0.at >= max(start, trend.from) && $0.at <= now })
            XCTAssertTrue(trend.balancePoints.dropFirst().contains { !$0.connect })
            var covered = 0.0, used = 0.0
            for (a, b) in zip(trend.balancePoints, trend.balancePoints.dropFirst()) where b.connect {
                covered += b.at.timeIntervalSince(a.at)
                used += a.remaining - b.remaining
            }
            XCTAssertEqual(trend.totalUsed, used)
            XCTAssertEqual(trend.coverageSeconds, covered)
            XCTAssertLessThan(covered, now.timeIntervalSince(max(start, trend.from)))
            XCTAssertNil(reading.windows[0].usageTrend)
            XCTAssertEqual(DemoTrend.project(projected, range: .week), projected)
        }
    }

    func testDemoDoesNotInventConsumptionForSparseOrIneligibleWindows() throws {
        var reading = fixture(elapsed: 90)
        let sparse = try XCTUnwrap(DemoTrend.project(reading, range: .hour).windows[0].usageTrend)
        XCTAssertEqual(sparse.balancePoints.count, 1)
        XCTAssertEqual(sparse.status, "collecting")
        XCTAssertNil(sparse.totalUsed)
        XCTAssertEqual(sparse.coverageSeconds, 0)
        let original = reading.windows[0]
        for change: (inout QuotaWindow) -> Void in [
            { $0.startsAt = nil }, { $0.resetsAt = self.now }, { $0.startsAt = self.now.addingTimeInterval(1) },
            { $0.unlimited = true }, { $0.group = "reserve" }, { $0.remainingPercent = nil }, { $0.unit = "credits" }
        ] {
            reading.windows[0] = original
            change(&reading.windows[0])
            XCTAssertEqual(DemoTrend.project(reading, range: .hour), reading)
        }
        reading.windows[0] = original
        reading.lastSuccessAt = nil
        XCTAssertEqual(DemoTrend.project(reading, range: .day), reading)
    }

    @MainActor
    func testDemoProjectionIsRestrictedToDemoAndNeverEntersTheReadingCache() throws {
        let suite = "TokenBar.DemoProjection." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = AppStore(directory: directory, startTimers: false, defaults: preferences, startInDemo: true)
        defer {
            store.stop()
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let account = try XCTUnwrap(store.accounts.first { $0.provider == .codex })
        let reading = try XCTUnwrap(store.presentationReading(for: account, range: .hour))
        let window = try XCTUnwrap(reading.visibleWindows.first)
        XCTAssertNotNil(window.usageTrend)
        XCTAssertNil(store.readingCache[account.id]?.reading?.windows.first?.usageTrend)
        let claude = try XCTUnwrap(store.accounts.first { $0.provider == .claude })
        for range in QuotaHistoryRange.allCases {
            let windows = try XCTUnwrap(store.presentationReading(for: claude, range: range)).visibleWindows
            XCTAssertEqual(windows.count, 2)
            for item in windows {
                let trend = try XCTUnwrap(item.usageTrend)
                XCTAssertEqual(trend.range, range)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(trend.balancePoints.first?.at), try XCTUnwrap(item.startsAt))
            }
        }
        if let path = ProcessInfo.processInfo.environment["TOKENBAR_ANALYSIS_PREVIEW_PATH"], !path.isEmpty {
            let selection = QuotaAnalysisSelection(accountID: account.id.uuidString,
                windowKey: try XCTUnwrap(QuotaWindowSemantics(window)).selectionKey)
            let host = NSHostingView(rootView: QuotaAnalysisView(store: store, initialSelection: selection)
                .padding(12).frame(width: 900).background(PanelStyle.background))
            let panel = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 900, height: 740),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = host
            defer { panel.contentView = nil; panel.close() }
            host.layoutSubtreeIfNeeded()
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let output = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("analysis-demo.png")
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output, options: .atomic)
        }
        store.exitDemo()
        store.accounts = [account]
        store.setReading(fixture(), for: account)
        XCTAssertNil(store.presentationReading(for: account)?.windows.first?.usageTrend)
    }
}
