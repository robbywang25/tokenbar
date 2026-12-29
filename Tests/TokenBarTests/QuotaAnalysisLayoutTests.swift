import AppKit
import SwiftUI
import XCTest
@testable import TokenBar

final class QuotaAnalysisLayoutTests: XCTestCase {
    @MainActor
    func testAnalysisPlotRendersEndpointsAndComparisonWithoutBridgingTheGap() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(100)
        func point(_ seconds: TimeInterval, _ balance: Double, _ connected: Bool) -> QuotaBalancePoint {
            QuotaBalancePoint(at: start.addingTimeInterval(seconds), remaining: balance, connect: connected)
        }
        let data = [point(0, 100, false), point(30, 75, true), point(70, 25, false), point(100, 0, true)]
        for width in [159, 409] {
            let plot = QuotaAnalysisPlot(primary: data,
                secondary: [point(0, 40, false), point(100, 40, true)],
                resetDates: [start.addingTimeInterval(50)], from: start, to: end,
                primaryColor: .red, secondaryColor: .blue, selectedPoint: data.last)
                .frame(width: CGFloat(width), height: 109)
                .background(Color.white)
                .environment(\.colorScheme, .light)
            // Render through AppKit into an explicit software bitmap. The
            // virtual Intel runner has a display but no usable Metal device.
            let view = NSHostingView(rootView: plot)
            view.setFrameSize(NSSize(width: width, height: 109))
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 109, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, width)
            XCTAssertEqual(bitmap.pixelsHigh, 109)
            var reds = Set<Int>()
            var blues = Set<Int>()
            for x in 0..<width {
                for y in 0..<bitmap.pixelsHigh {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if color.redComponent - color.blueComponent > 0.55 { reds.insert(x) }
                    if color.blueComponent - color.redComponent > 0.55 { blues.insert(x) }
                }
            }
            XCTAssertTrue(reds.contains(4), "The 100% endpoint is visible")
            XCTAssertTrue(reds.contains(width - 5), "The 0% selection stays on the plot")
            XCTAssertTrue(reds.isDisjoint(with: (width * 4 / 10)...(width * 6 / 10)))
            XCTAssertGreaterThan(blues.count, width / 3, "Comparison is visible")
            XCTAssertLessThan(blues.count, width * 4 / 5, "Comparison remains dashed")
        }
    }

    func testAnalysisPreservesZeroUnknownAndStaleReadings() {
        XCTAssertEqual(AnalysisText.percent(0), "0%")
        XCTAssertEqual(AnalysisText.percent(0, stale: true), "~0%")
        XCTAssertEqual(AnalysisText.percent(nil, stale: true), "—")
        XCTAssertEqual(AnalysisText.percent(101), "—")
        XCTAssertEqual(AnalysisText.number(nil), "—")
        XCTAssertEqual(AnalysisText.number(.nan), "—")
        XCTAssertEqual(AnalysisText.duration(0), "0 分钟")
        XCTAssertEqual(AnalysisText.duration(30), "不足 1 分钟")
        XCTAssertEqual(AnalysisText.duration(3_660), "1 小时 1 分")
        XCTAssertEqual(AnalysisText.duration(nil), "—")
        XCTAssertFalse(AnalysisText.guidance(direct: false, recording: false, loading: false, demo: false).contains("开启"))
        XCTAssertTrue(AnalysisText.guidance(direct: true, recording: false, loading: false, demo: false).contains("开启"))
        let now = Date()
        let window = QuotaWindow(id: "weekly", label: "周额度", remainingPercent: 42)
        var reading = AccountReading(status: .needsAuth, checkedAt: now, lastSuccessAt: now, windows: [window])
        XCTAssertEqual(AnalysisText.remaining(window, reading: reading, at: now), "—")
        reading.status = .stale
        XCTAssertEqual(AnalysisText.remaining(window, reading: reading, at: now), "~42%")
        reading.lastSuccessAt = nil
        XCTAssertEqual(AnalysisText.remaining(window, reading: reading, at: now), "—")
    }

    @MainActor
    func testProjectedLocalHistorySupportsAnalysisWithoutChangingOriginalReading() throws {
        let suite = "TokenBar.AnalysisHistory." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = AppStore(directory: directory, startTimers: false, defaults: preferences)
        defer {
            store.stop()
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let account = AccountConfig(provider: .codex, name: "Synthetic", method: .localFile, location: "/unused")
        let window = QuotaWindow(id: "weekly", label: "周额度", remainingPercent: 71)
        let selection = QuotaAnalysisSelection(accountID: account.id.uuidString,
            windowKey: try XCTUnwrap(QuotaWindowSemantics(window)).selectionKey)
        store.accounts = [account]
        store.setLocalHistoryEnabled(true)
        let key = AccountIdentity.verifiedKey(provider: "codex", accountID: "synthetic")
        var reading = AccountReading(status: .connected, checkedAt: store.now, lastSuccessAt: store.now,
                                     windows: [window], identityKey: key)
        store.setReading(reading, for: account)
        let first = try XCTUnwrap(QuotaAnalysisProjection(store: store, selection: selection).selected)
        XCTAssertEqual(first.summary(for: .hour, now: store.now).status, "collecting")
        XCTAssertNil(first.summary(for: .hour, now: store.now).used)
        store.now = store.now.addingTimeInterval(120)
        reading.checkedAt = store.now
        reading.lastSuccessAt = store.now
        reading.windows[0].remainingPercent = 66
        store.setReading(reading, for: account)
        let next = try XCTUnwrap(QuotaAnalysisProjection(store: store, selection: selection).selected)
        XCTAssertEqual(next.summary(for: .hour, now: store.now).used, 5)
        XCTAssertEqual(next.summary(for: .week, now: store.now), .missing)
        XCTAssertNil(store.readings[account.id]?.windows.first?.usageTrend)
        store.setLocalHistoryEnabled(false)
        XCTAssertNil(QuotaAnalysisProjection(store: store, selection: selection).selected?.window.usageTrend)
    }

    func testChartAreaDoesNotBridgeGapsAndComparisonNeedsAnExactSample() {
        let start = Date(timeIntervalSince1970: 1_793_155_200)
        let points = [0, 20, 80, 100].enumerated().map { index, seconds in
            QuotaBalancePoint(at: start.addingTimeInterval(Double(seconds)), remaining: 80, connect: index == 1 || index == 3)
        }
        let path = QuotaTrendArea(points: points, from: start, to: start.addingTimeInterval(100))
            .path(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertTrue(path.contains(CGPoint(x: 10, y: 50)))
        XCTAssertFalse(path.contains(CGPoint(x: 50, y: 50)))
        XCTAssertTrue(path.contains(CGPoint(x: 90, y: 50)))
        XCTAssertEqual(QuotaSampleLookup.exact(at: points[1].at, in: points), points[1])
        XCTAssertNil(QuotaSampleLookup.exact(at: points[1].at.addingTimeInterval(0.5), in: points))
        XCTAssertNil(QuotaSampleLookup.exact(at: start, in: []))
    }

    @MainActor
    func testEachBodyBuildsRowsAndCalendarOnceForThousandAccounts() throws {
        try withLargeAnalysisStore { store, selection in
            var builds: [QuotaAnalysisProjectionStep: Int] = [:]
            let view = QuotaAnalysisView(store: store, initialSelection: selection,
                projectionDidBuild: { builds[$0, default: 0] += 1 })
            let host = mountedAnalysis(view)
            XCTAssertEqual(builds[.rows], 1, "Pickers, comparison and recap must share this render's rows.")
            XCTAssertEqual(builds[.calendar], 1, "Both plotted accounts must share this render's calendar events.")
            builds = [:]
            store.readings.removeValue(forKey: store.accounts[0].id)
            host.layoutSubtreeIfNeeded()
            // macOS 15 can deliver the ObservedObject invalidation on the
            // next run-loop turn. Keep the same host and wait for that
            // render, without replacing the root view or changing the store.
            let deadline = Date().addingTimeInterval(5)
            while builds[.rows] == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(builds[.rows], 1, "A new body must rebuild from the current store rather than reuse stale rows.")
        }
    }

    @MainActor
    func testThousandAccountProjectionPreservesSelectionComparisonAndObservedMarkers() throws {
        try withLargeAnalysisStore { store, selection in
            let account = store.accounts[0]
            let reading = try XCTUnwrap(store.readings[account.id])
            let archivedReset = store.now.addingTimeInterval(-900)
            store.resetCalendarHistory.mergeSynced([
                QuotaResetRecord(id: "weekly", label: "weekly", group: "default", resetsAt: archivedReset)
            ], account: account, reading: reading, at: store.now)
            let projection = QuotaAnalysisProjection(store: store, selection: selection)
            let legacyRows = store.orderedAccounts.filter(\.enabled).flatMap { account -> [QuotaAnalysisRow] in
                guard let reading = store.readings[account.id] else { return [] }
                return reading.visibleWindows.compactMap { window in
                    QuotaAnalysisRow(account: account, reading: reading, window: window,
                        accountLabel: store.accountRegistry.accountIdentityLabel(account),
                        product: store.quotaProduct(for: account, reading: reading),
                        verifiedEmail: store.accountRegistry.accountEmail(account))
                }
            }
            XCTAssertEqual(projection.rows.count, 3_000)
            XCTAssertEqual(projection.rows.map(\.id), legacyRows.map(\.id))
            XCTAssertEqual(projection.rows.map(\.accountLabel), legacyRows.map(\.accountLabel))
            XCTAssertEqual(projection.rows.map(\.verifiedEmail), legacyRows.map(\.verifiedEmail))
            XCTAssertEqual(projection.selected?.id, selection.selected(in: legacyRows)?.id)
            XCTAssertEqual(projection.windowChoices.map { $0.window.id }, ["session", "weekly", "monthly"])
            let selected = try XCTUnwrap(projection.selected)
            let legacyCandidates = legacyRows.filter { selected.isComparable(to: $0) }
            XCTAssertEqual(projection.comparisonCandidates.count, 999)
            XCTAssertEqual(projection.comparisonCandidates.map(\.id), legacyCandidates.map(\.id))
            XCTAssertEqual(projection.comparison?.account.id, store.accounts[1].id)
            XCTAssertEqual(projection.events, store.calendarModel(at: store.now).events)
            XCTAssertEqual(selected.resetMarkers(in: projection.events, from: store.now.addingTimeInterval(-3_600),
                to: store.now, now: store.now), [archivedReset, store.now.addingTimeInterval(-300)])
            XCTAssertEqual(projection.comparison?.resetMarkers(in: projection.events,
                from: store.now.addingTimeInterval(-3_600), to: store.now, now: store.now), [store.now.addingTimeInterval(-300)])

            // A new render must honor changed readings, account switches and archive identity guards.
            store.readings[account.id]?.identityKey = "replacement-identity"
            store.accounts[1].enabled = false
            let updated = QuotaAnalysisProjection(store: store, selection: selection)
            XCTAssertEqual(updated.rows.count, 2_997)
            XCTAssertNil(updated.comparison)
            XCTAssertEqual(updated.selected?.resetMarkers(in: updated.events,
                from: store.now.addingTimeInterval(-3_600), to: store.now, now: store.now), [store.now.addingTimeInterval(-300)])
            XCTAssertEqual(projection.rows.count, 3_000, "The previous render remains an immutable value snapshot.")
        }
    }

    @MainActor
    func testMeasureThousandAccountAnalysisBody() throws {
        try withLargeAnalysisStore { store, selection in
            let view = QuotaAnalysisView(store: store, initialSelection: selection)
            let host = mountedAnalysis(view)
            measure {
                store.now = store.now.addingTimeInterval(1)
                host.layoutSubtreeIfNeeded()
            }
        }
    }

    @MainActor
    private func mountedAnalysis(_ view: QuotaAnalysisView) -> NSView {
        let host = NSHostingView(rootView: ScrollView { view }.frame(width: 900, height: 680))
        host.sizingOptions = []
        host.setFrameSize(CGSize(width: 900, height: 680))
        host.layoutSubtreeIfNeeded()
        return host
    }

    @MainActor
    private func withLargeAnalysisStore(_ action: (AppStore, QuotaAnalysisSelection) throws -> Void) throws {
        let suite = "TokenBar.LargeQuotaAnalysis." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(directory: directory, startTimers: false, defaults: preferences)
        defer { store.stop() }
        let now = Date(timeIntervalSince1970: 1_793_155_200)
        store.now = now
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now, bucketSeconds: 300,
            balancePoints: [QuotaBalancePoint(at: now.addingTimeInterval(-600), remaining: 80, connect: false),
                            QuotaBalancePoint(at: now, remaining: 75, connect: true)],
            totalUsed: 5, coverageSeconds: 600, observedAt: now)
        let windows = ["session", "weekly", "monthly"].map { id in
            QuotaWindow(id: id, label: id, remainingPercent: 75, resetsAt: now.addingTimeInterval(3_600),
                startsAt: now.addingTimeInterval(-3_600), usageTrend: trend)
        }
        store.accounts = (0..<1_000).map { index in
            AccountConfig(provider: .codex, name: "Synthetic \(index)", method: .localFile,
                location: directory.appendingPathComponent("unused-\(index)").path)
        }
        for (index, account) in store.accounts.enumerated() {
            let reset = QuotaResetRecord(id: "weekly", label: "weekly", group: "default", resetsAt: now.addingTimeInterval(-300))
            store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                windows: windows, email: "account-\(index)@example.test", identityKey: account.id.uuidString,
                resetHistory: [reset])
        }
        let selection = QuotaAnalysisSelection(accountID: store.accounts[0].id.uuidString,
            windowKey: try XCTUnwrap(QuotaWindowSemantics(windows[1])).selectionKey,
            comparisonID: store.accounts[1].id.uuidString)
        try action(store, selection)
    }

    @MainActor
    func testExportPresentationKeepsHostAcrossRefreshAndRestoresOrdinaryDismissal() async throws {
        let suite = "TokenBar.QuotaExportPolicy." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let storage = GodSessionStorage(read: { _ in XCTFail("Export policy must not read credentials"); throw GodError.signedOut },
            write: { _, _ in XCTFail("Export policy must not write credentials") },
            delete: { _ in XCTFail("Export policy must not delete credentials") })
        let authentication = GodAuthentication(directory: directory, storage: storage)
        let store = AppStore(directory: directory, startTimers: false, defaults: defaults)
        XCTAssertTrue(PopoverPolicy(signingInWithCode: authentication.isSigningIn && !(authentication.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        store.isPresentingFileExporter = true
        XCTAssertFalse(PopoverPolicy(signingInWithCode: authentication.isSigningIn && !(authentication.userCode ?? "").isEmpty, fileExporterPresented: store.isPresentingFileExporter).dismissesOnFocusLoss)
        await store.refreshScheduler.refresh()
        XCTAssertTrue(store.isPresentingFileExporter)
        XCTAssertFalse(PopoverPolicy(signingInWithCode: authentication.isSigningIn && !(authentication.userCode ?? "").isEmpty, fileExporterPresented: store.isPresentingFileExporter).dismissesOnFocusLoss)
        XCTAssertFalse(try store.storeCloudSync.exportCloudRecords().keys.contains { $0.lowercased().contains("export") })
        store.isPresentingFileExporter = false
        XCTAssertTrue(PopoverPolicy(signingInWithCode: authentication.isSigningIn && !(authentication.userCode ?? "").isEmpty, fileExporterPresented: store.isPresentingFileExporter).dismissesOnFocusLoss)
    }

    @MainActor
    func testAnalysisFitsWideAndNarrowPanelWithoutChangingSelection() throws {
        let suite = "TokenBar.QuotaAnalysisLayout." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(directory: directory, startTimers: false, defaults: preferences)
        let now = Date(timeIntervalSince1970: 1_793_155_200)
        store.now = now
        let accounts = (0..<2).map { index in
            AccountConfig(provider: .codex, name: "Synthetic \(index)", method: .localFile,
                location: directory.appendingPathComponent("unused-\(index)").path)
        }
        let quota = QuotaWindow(id: "weekly", label: "每周额度", remainingPercent: 62,
            resetsAt: now.addingTimeInterval(6 * 86_400), startsAt: now.addingTimeInterval(-86_400))
        store.accounts = accounts
        for (index, account) in accounts.enumerated() {
            var points: [QuotaBalancePoint] = []
            for step in 0...30 {
                if index == 0 && step == 15 { continue }
                let at = now.addingTimeInterval(Double(step - 30) * 120)
                let primary = 94 - (step / 4) * 4 - (step >= 18 ? 4 : 0)
                let secondary = 83 - (step / 3) * 3 - (step >= 8 ? 10 : 0) - (step >= 23 ? 8 : 0)
                let connected = step > 0 && !(index == 0 && step == 16)
                points.append(.init(at: at, remaining: Double(index == 0 ? primary : secondary), connect: connected))
            }
            var accountQuota = quota
            accountQuota.remainingPercent = points.last?.remaining
            let used = zip(points, points.dropFirst()).reduce(0.0) { total, pair in
                total + (pair.1.connect ? pair.0.remaining - pair.1.remaining : 0)
            }
            accountQuota.usageTrend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now,
                bucketSeconds: 300, balancePoints: points, totalUsed: used,
                coverageSeconds: Double(points.filter(\.connect).count) * 120, observedAt: now)
            let email = index == 0 ? "studio@example.test" : "account-1-long-but-valid-display-name@example.test"
            store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                windows: [accountQuota], email: email, identityKey: account.id.uuidString)
        }
        let semantics = try XCTUnwrap(QuotaWindowSemantics(quota))
        let selection = QuotaAnalysisSelection(accountID: accounts[0].id.uuidString, windowKey: semantics.selectionKey,
                                               comparisonID: accounts[1].id.uuidString)
        selection.save(to: preferences)
        let cases: [(CGFloat, QuotaAnalysisGrouping, ColorScheme, String?)] = [
            (520, .account, .light, nil), (900, .account, .light, ""), (520, .email, .dark, nil),
            (900, .email, .light, nil), (900, .account, .dark, "-dark"), (388, .account, .light, "-narrow")
        ]
        for (width, grouping, scheme, suffix) in cases {
            let host = NSHostingView(rootView: QuotaAnalysisView(store: store, initialGrouping: grouping)
                .padding(12).frame(width: width).background(PanelStyle.background).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: width, height: 740),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let fitted = host.fittingSize
            XCTAssertEqual(fitted.width, width, accuracy: 0.5)
            XCTAssertTrue(fitted.height.isFinite)
            XCTAssertGreaterThan(fitted.height, 350)
            XCTAssertLessThan(fitted.height, 1_400)
            for _ in 0..<3 {
                host.needsLayout = true; host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.fittingSize.width, fitted.width, accuracy: 0.5)
                XCTAssertEqual(host.fittingSize.height, fitted.height, accuracy: 0.5)
            }
            XCTAssertEqual(QuotaAnalysisSelection.load(from: preferences), selection)
            if let suffix, let path = ProcessInfo.processInfo.environment["TOKENBAR_ANALYSIS_PREVIEW_PATH"], !path.isEmpty {
                let file = URL(fileURLWithPath: path)
                let output = file.deletingLastPathComponent()
                    .appendingPathComponent(file.deletingPathExtension().lastPathComponent + suffix + ".png")
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                host.setFrameSize(fitted); host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output, options: .atomic)
            }
        }
    }
}
