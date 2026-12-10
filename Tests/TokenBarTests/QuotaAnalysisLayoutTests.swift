import AppKit
import SwiftUI
import XCTest
@testable import TokenBar

final class QuotaAnalysisLayoutTests: XCTestCase {
    @MainActor
    func testEachBodyBuildsRowsAndCalendarOnceForThousandAccounts() throws {
        try withLargeAnalysisStore { store, selection in
            var builds: [QuotaAnalysisProjectionStep: Int] = [:]
            let view = QuotaAnalysisView(store: store, initialSelection: selection,
                projectionDidBuild: { builds[$0, default: 0] += 1 })
            _ = view.body
            XCTAssertEqual(builds[.rows], 1, "Pickers, comparison and recap must share this render's rows.")
            XCTAssertEqual(builds[.calendar], 1, "Both plotted accounts must share this render's calendar events.")
            builds = [:]
            store.readings.removeValue(forKey: store.accounts[0].id)
            _ = view.body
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
            measure { _ = view.body }
        }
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
        var points: [QuotaBalancePoint] = []
        for index in 0...10 {
            let seconds: Double = Double(index - 10) * 120
            let at = now.addingTimeInterval(seconds)
            let remaining = Double(90 - index)
            points.append(QuotaBalancePoint(at: at, remaining: remaining, connect: index > 0))
        }
        let trend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3_600), to: now, bucketSeconds: 300,
            balancePoints: points, totalUsed: 10, coverageSeconds: 1200, observedAt: now)
        let quota = QuotaWindow(id: "weekly", label: "每周独立额度", remainingPercent: 80,
            resetsAt: now.addingTimeInterval(6 * 86_400), startsAt: now.addingTimeInterval(-86_400), usageTrend: trend)
        store.accounts = accounts
        for (index, account) in accounts.enumerated() {
            var accountQuota = quota
            if index == 1 {
                accountQuota.remainingPercent = 60
                var comparisonTrend = trend
                comparisonTrend.balancePoints = points.map { point in
                    QuotaBalancePoint(at: point.at, remaining: point.remaining - 20, connect: point.connect)
                }
                accountQuota.usageTrend = comparisonTrend
            }
            store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                windows: [accountQuota], email: "account-\(index)-long-but-valid-display-name@example.test", identityKey: account.id.uuidString)
        }
        let semantics = try XCTUnwrap(QuotaWindowSemantics(quota))
        let selection = QuotaAnalysisSelection(accountID: accounts[0].id.uuidString, windowKey: semantics.selectionKey,
                                               comparisonID: accounts[1].id.uuidString)
        selection.save(to: preferences)
        for (width, grouping) in [(520.0, QuotaAnalysisGrouping.account), (900.0, .account), (520.0, .email), (900.0, .email)] {
            let host = NSHostingView(rootView: QuotaAnalysisView(store: store, initialGrouping: grouping).frame(width: width).background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: width, height: 740),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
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
            if width == 900, grouping == .account, let path = ProcessInfo.processInfo.environment["TOKENBAR_ANALYSIS_PREVIEW_PATH"], !path.isEmpty {
                let output = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                host.setFrameSize(fitted); host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output, options: .atomic)
            }
        }
    }
}
