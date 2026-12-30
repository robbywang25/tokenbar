import AppKit
import SwiftUI
import XCTest

@testable import TokenBar

final class QuotaShareTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_155_200)
    private let marker = "ExamplePrivateMarker"
    private func row(used: Double? = 14.92, coverage: Double = 900, readingStatus: ReadingStatus = .connected,
                     history: String = "ready", product: String? = "ExamplePrivateMarkerProduct",
                     id: UUID = UUID(), source: String = "ExamplePrivateMarkerFile",
                     identity: String = UUID().uuidString, email: String = "ExamplePrivateMarker@example.test",
                     age: TimeInterval = 0) throws -> QuotaAnalysisRow {
        let account = AccountConfig(provider: .snapshot, name: marker + " Name", method: .snapshotFile,
                                    location: "/tmp/" + source, sourceAccountID: marker + "ID", serviceLabel: marker + " service")
        var fixture = account
        fixture.id = id
        let at = now.addingTimeInterval(-age)
        let trend = QuotaUsageTrend(status: history, from: at.addingTimeInterval(-3600), to: at,
            bucketSeconds: 300, balancePoints: [
                QuotaBalancePoint(at: at.addingTimeInterval(-coverage), remaining: 90, connect: false),
                QuotaBalancePoint(at: at, remaining: 75, connect: coverage > 0)
            ], totalUsed: used, coverageSeconds: coverage, observedAt: at)
        let window = QuotaWindow(id: marker + "window", label: marker + " **@channel**\n", remainingPercent: 75,
                                 resetsAt: now.addingTimeInterval(3_600), startsAt: now.addingTimeInterval(-3_600),
                                 group: "default", model: marker + "model", usageTrend: trend)
        let reading = AccountReading(status: readingStatus, checkedAt: at, lastSuccessAt: at,
                                     windows: [window], credits: 1003, name: marker, email: email,
                                     detail: marker + " failure", identityKey: identity, planName: marker + " Pro")
        return try XCTUnwrap(QuotaAnalysisRow(account: fixture, reading: reading, window: window,
            accountLabel: marker + " =SUM(1,2)\r\n" + email, product: product, verifiedEmail: email))
    }

    private func summary(_ primary: QuotaAnalysisRow, _ comparison: QuotaAnalysisRow? = nil,
                         generation: Int = 1, range: QuotaHistoryRange = .hour, demo: Bool = false) throws -> QuotaShareSummary {
        try XCTUnwrap(QuotaShareSummary(primary: primary, comparison: comparison, generation: generation,
                                       range: range, demo: demo, now: now))
    }

    func testOnlyFixedWordsAndNumbersLeaveTheViewAndCSVRetainsItsOriginalFields() throws {
        let first = try row()
        let other = try row(used: 2.6, coverage: 3600)
        let text = try summary(first, other).text
        let csv = QuotaRecapCSV.make(rows:[first,other],range:.hour,now:now)
        XCTAssertTrue(csv.contains(marker))
        XCTAssertTrue(csv.contains("@example.test"))
        XCTAssertTrue(csv.contains("14.92"))
        for secret in [marker,"@","channel","SUM","1003",first.account.id.uuidString,
                       first.reading.identityKey!,other.reading.identityKey!,"/tmp/","**","2026-","T00:",":00"] {
            XCTAssertFalse(text.contains(secret))
        }
        XCTAssertTrue(text.contains("已观测消耗 约 14.9 个百分点"))
        XCTAssertTrue(text.contains("覆盖 25%"))
        XCTAssertTrue(text.contains("部分记录"))
        XCTAssertTrue(text.contains("对照窗口"))
        XCTAssertTrue(text.contains("分别计算"))
        XCTAssertFalse(text.contains("差值"))
        XCTAssertFalse(text.contains("预测"))
    }

    func testNoSubstitutionWhenPeriodAccountOrComparisonIsNotAvailable() throws {
        let a = try row()
        let same = try row(identity:a.reading.identityKey!)
        XCTAssertNil(QuotaShareSummary(primary:a,comparison:same,generation:1,range:.hour,demo:false,now:now))
        XCTAssertNil(QuotaShareSummary(primary:a,comparison:try row(product:nil),generation:1,range:.hour,demo:false,now:now))
        XCTAssertNil(QuotaShareSummary(primary:nil,comparison:a,generation:1,range:.hour,demo:false,now:now))
        let differentRange=try summary(a,range:.week).text
        XCTAssertTrue(differentRange.contains("7 天"))
        XCTAssertTrue(differentRange.contains("未提供记录"))
        XCTAssertFalse(differentRange.contains("14.9"))
        let noAccess=try summary(row(readingStatus:.needsAuth)).text
        XCTAssertFalse(noAccess.contains("14.9"))
        XCTAssertTrue(noAccess.contains("未提供记录"))
    }

    func testZeroUnknownTinyAndPartialAreNotInterchangeable() throws {
        XCTAssertTrue(try summary(row(used:0)).text.contains("消耗 0 个百分点"))
        XCTAssertTrue(try summary(row(used:0.0000003)).text.contains("消耗 不足 0.1 个百分点"))
        XCTAssertTrue(try summary(row(used:5.99)).text.contains("消耗 约 6 个百分点"))
        XCTAssertTrue(try summary(row(used:101.2)).text.contains("消耗 101.2 个百分点"))
        XCTAssertTrue(try summary(row(used:nil)).text.contains("消耗 —"))
        XCTAssertTrue(try summary(row(used:.nan)).text.contains("消耗 —"))
        XCTAssertTrue(try summary(row(used:0,coverage:0)).text.contains("消耗 —"))
        XCTAssertTrue(try summary(row(coverage:3599.99)).text.contains("覆盖 99.9%"))
        XCTAssertFalse(try summary(row(coverage:3599.99)).text.contains("100%"))
        XCTAssertTrue(try summary(row(coverage:.infinity)).text.contains("未提供记录"))
        XCTAssertTrue(try summary(row(coverage:0, history:"collecting")).text.contains("积累中"))
    }

    func testHistoryTimingBucketsDoNotIncludeAbsoluteTimesAndDemoIsExplicit() throws {
        for (age, expected) in [(0.0,"2 分钟内"),(120,"2 至 15 分钟"),(900,"15 至 60 分钟"),
                                (3600,"1 至 24 小时"),(86401,"已满一天")] {
            let history=try summary(row(age:age),demo:true).text
            XCTAssertTrue(history.contains("演示数据"))
            XCTAssertTrue(history.contains(expected))
            if age>=120 { XCTAssertTrue(history.contains("历史记录")) }
            XCTAssertFalse(history.contains("179315"))
        }
        XCTAssertTrue(try summary(row(age:-120)).text.contains("未提供记录"))
    }

    @MainActor
    func testNoClipboardSideEffectsOnSourceIdentityRangeDemoGenerationOrSampleChanges() throws {
        let first=try row()
        let document=try summary(first)
        let id=first.account.id
        let identity=first.reading.identityKey!
        let cases:[QuotaShareSummary?] = [
            nil, try summary(row()),try summary(first,generation:2),try summary(first,demo:true),
            try summary(first,range:.day),try summary(row(id:id,source:"another",identity:identity)),
            try summary(row(id:id,identity:"changed")),try summary(row(id:id,identity:identity,email:"different@example.test")),
            try summary(row(used:80,id:id,identity:identity)),try summary(row(used:14.91,id:id,identity:identity)),try summary(first,row())
        ]
        var captured:[String]=[]
        for next in cases {
            XCTAssertFalse(document.copy(ifCurrent:next){captured.append($0);return true})
        }
        XCTAssertTrue(captured.isEmpty)
        XCTAssertFalse(document.copy(ifCurrent:document){_ in false})
        XCTAssertTrue(document.copy(ifCurrent:document){captured.append($0);return true})
        XCTAssertEqual(captured,[document.text])
    }

    @MainActor
    func testPreviewAndLocalPlainTextMatchInPrivatePasteboard() throws {
        let board=NSPasteboard.withUniqueName()
        defer {board.releaseGlobally()}
        let shown=try summary(row(),row(used:0))
        XCTAssertTrue(shown.copy(ifCurrent:shown) { QuotaShareClipboard.put($0,on:board) })
        XCTAssertEqual(board.string(forType:.string),shown.text)
        XCTAssertTrue(board.types?.contains(QuotaShareClipboard.transient)==true)
        XCTAssertNil(board.data(forType:.rtf))
        XCTAssertNil(board.data(forType:.html))
        XCTAssertFalse(board.string(forType:.string)?.contains(marker)==true)
    }

    func testStaleSourceAndInvalidHistoryCannotLookLikeFreshCompleteData() throws {
        let value = try row()
        var earlier = value.reading
        earlier.sourceCollectedAt = now.addingTimeInterval(-7200)
        earlier.sourceCollectedAtPresent = true
        let fromCache = try XCTUnwrap(QuotaAnalysisRow(account: value.account, reading: earlier,
            window: value.window, accountLabel: marker, product: marker))
        let text = try summary(fromCache).text
        XCTAssertTrue(text.contains("历史记录"))
        XCTAssertTrue(text.contains("1 至 24 小时"))
        XCTAssertFalse(text.contains("2 分钟内"))
        for reason in ["invalid_data", "duplicate"] {
            var invalid = value.reading
            invalid.reason = reason
            let bad = try XCTUnwrap(QuotaAnalysisRow(account: value.account, reading: invalid, window: value.window,
                accountLabel: marker, product: marker))
            XCTAssertFalse(try summary(bad).text.contains("14.9"))
        }
    }

    @MainActor
    func testPreviewFitsNarrowAndWideWindowsAndReceivesBothActions() throws {
        let app = NSApplication.shared
        let axKey = "accessibilityEnhancedUserInterface"
        try XCTSkipUnless(app.responds(to: NSSelectorFromString("isAccessibilityEnhancedUserInterface"))
            && app.responds(to: NSSelectorFromString("setAccessibilityEnhancedUserInterface:")))
        let original = app.value(forKey: axKey)
        app.setValue(true, forKey: axKey)
        defer { app.setValue(original, forKey: axKey) }
        func elements(_ root: NSObject) -> [NSObject] {
            guard root.responds(to: NSSelectorFromString("accessibilityChildren")) else { return [root] }
            let children = root.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
            return [root] + children.flatMap(elements)
        }
        func name(_ node: NSObject) -> String {
            ["accessibilityLabel","accessibilityTitle","accessibilityValue"].compactMap {
                node.responds(to:NSSelectorFromString($0)) ? node.value(forKey:$0) as? String : nil
            }.joined(separator:" ")
        }
        let shown = try summary(row(used: 5.99), row(used: 0.05, coverage: 3599.99, age: 10_800), demo: true)
        for width in [CGFloat(280), 336, 490, 768] {
            var copied = 0, dismissed = 0
            let card = QuotaShareCard(text: shown.text, feedback: nil, copy: { copied += 1 }, close: { dismissed += 1 })
            let host = NSHostingView(rootView: card.frame(width: width)
                .background(PanelStyle.background)
                .environment(\.colorScheme, width == 336 ? .dark : .light))
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: 460),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: width == 336 ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let frame = host.fittingSize
            XCTAssertEqual(frame.width,width,accuracy:0.5)
            XCTAssertGreaterThan(frame.height,110)
            XCTAssertLessThan(frame.height,520)
            host.setFrameSize(frame)
            host.layoutSubtreeIfNeeded()
            let labels = elements(window)
            guard let copy = labels.first(where: { name($0).contains("复制摘要") }),
                  let close = labels.first(where: { name($0).contains("关闭分享摘要") }) else {
                return XCTFail("分享操作不可访问")
            }
            XCTAssertEqual((copy as AnyObject).accessibilityPerformPress?(),true)
            XCTAssertEqual((close as AnyObject).accessibilityPerformPress?(),true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertEqual(copied,1)
            XCTAssertEqual(dismissed,1)
            XCTAssertFalse(labels.contains { name($0).contains(marker) })
            if let path = ProcessInfo.processInfo.environment["TOKENBAR_SHARE_PREVIEW_DIR"], !path.isEmpty {
                let directory = URL(fileURLWithPath: path,isDirectory:true)
                try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                host.cacheDisplay(in:host.bounds,to:rep)
                let output = directory.appendingPathComponent("Share-\(Int(width)).png")
                try XCTUnwrap(rep.representation(using:.png,properties:[:])).write(to:output,options:.atomic)
            }
        }
    }
}
