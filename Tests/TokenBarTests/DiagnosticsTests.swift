import AppKit
import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class DiagnosticsTests: XCTestCase {
    func testCollectionRingKeepsOnlyLast128InCompletionOrder() throws {
        let diagnostics = Diagnostics()
        let account = AccountConfig(provider: .codex, name: "ignored", method: .localFile, location: "/ignored")
        for index in 0..<300 {
            diagnostics.recordCollection(account: account, startedAt: ProcessInfo.processInfo.systemUptime - Double(index),
                status: index < 172 ? .needsAuth : .connected)
        }
        let state = diagnostics.snapshot
        XCTAssertEqual(state.collectionCount, 300)
        XCTAssertEqual(state.collections.count, 128)
        XCTAssertTrue(state.collections.allSatisfy { $0.status == .connected })
        XCTAssertEqual(try XCTUnwrap(state.collections.first).durationMS, 172_000, accuracy: 1_000)
        XCTAssertEqual(try XCTUnwrap(state.collections.last).durationMS, 299_000, accuracy: 1_000)
        XCTAssertTrue(Diagnostics().snapshot.collections.isEmpty, "Records must never be restored from disk.")
    }

    func testConcurrentCollectionCompletionsKeepExactCountAndBoundedStorage() {
        let diagnostics = Diagnostics()
        let account = AccountConfig(provider: .claude, name: "ignored", method: .keychain, location: "ignored")
        DispatchQueue.concurrentPerform(iterations: 512) { _ in
            diagnostics.recordCollection(account: account, startedAt: ProcessInfo.processInfo.systemUptime, status: .connected)
        }
        XCTAssertEqual(diagnostics.snapshot.collectionCount, 512)
        XCTAssertEqual(diagnostics.snapshot.collections.count, 128)
    }

    @MainActor
    func testReportNeverIncludesAccountReadingEndpointHostOrFilenameSecrets() throws {
        try withStore { store, root in
            let secrets = ["private-person@example.invalid", "sk-secret-token-1234567890", "/Users/private-owner/credentials.json",
                "private-ssh-host.internal", "https://private-endpoint.invalid/quota", "private-account-name", "private-response-body"]
            let diagnostics = Diagnostics()
            var account = AccountConfig(provider: .snapshot, name: secrets[5], method: .snapshotSSH,
                location: secrets[2], sourceAccountID: secrets[1], sshHost: secrets[3], serviceLabel: secrets[4])
            let reading = AccountReading(status: .unavailable, checkedAt: Date(), lastSuccessAt: nil,
                name: secrets[5], email: secrets[0], detail: secrets.joined(separator: " "), reason: secrets[6])
            diagnostics.recordCollection(account: account, startedAt: ProcessInfo.processInfo.systemUptime,
                status: reading.status, error: .invalidData)
            account.method = .snapshotURL; account.location = secrets[4]
            diagnostics.recordCollection(account: account, startedAt: ProcessInfo.processInfo.systemUptime, status: .connected)
            diagnostics.recordCollection(account: account, startedAt: ProcessInfo.processInfo.systemUptime, status: .connected, isGod: true)
            try store.persistence.save(secrets, name: secrets[0] + ".json")
            let report = diagnostics.report(persistence: store.persistence, polling: store.refreshScheduler.diagnosticsPollingState)
            for secret in secrets + [account.id.uuidString, root.path] { XCTAssertFalse(report.contains(secret), secret) }
            XCTAssertTrue(report.contains("source=ssh method=snapshotSSH"))
            XCTAssertTrue(report.contains("source=https method=snapshotURL"))
            XCTAssertTrue(report.contains("source=god method=god"))
            XCTAssertTrue(report.contains("status=unavailable error=invalidData"))
            XCTAssertTrue(report.contains("state=other-state-1 writes=1 bytes="))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [secrets[0] + ".json"])
        }
    }

    @MainActor
    func testSuccessfulWritesAccumulateBytesButSkippedAndFailedWritesDoNot() throws {
        try withStore { store, root in
            let persistence = store.persistence
            XCTAssertTrue(try persistence.save([1], name: "accounts.json"))
            let firstBytes = try Data(contentsOf: root.appendingPathComponent("accounts.json")).count
            XCTAssertFalse(try persistence.save([1], name: "accounts.json"))
            XCTAssertThrowsError(try persistence.save([2], name: "accounts.json", maximumBytes: 1))
            XCTAssertTrue(try persistence.save([1, 2], name: "accounts.json"))
            let nextBytes = try Data(contentsOf: root.appendingPathComponent("accounts.json")).count
            XCTAssertEqual(persistence.writeCounts["accounts.json"], 2)
            XCTAssertEqual(persistence.writeBytes["accounts.json"], firstBytes + nextBytes)
            let report = Diagnostics().report(persistence: persistence, polling: store.refreshScheduler.diagnosticsPollingState)
            XCTAssertTrue(report.contains("state=accounts.json writes=2 bytes=\(firstBytes + nextBytes)"))
        }
    }

    @MainActor
    func testSchedulerCountsActualCollectionSuccessAndFailureWithoutRecordingSkippedPolls() async throws {
        let probe = DiagnosticsHTTPProbe()
        let client = ProviderClient(credentialReader: { _, _ in throw ProviderError.needsAuth }, httpReader: { _ in try await probe.read() })
        try await withAsyncStore(client: client) { store, _ in
            let account = AccountConfig(provider: .snapshot, name: "ignored", method: .snapshotURL, location: "https://synthetic.invalid/quota")
            store.accounts = [account]
            let initial = Diagnostics.shared.snapshot.collectionCount
            await store.refreshScheduler.refresh(bypassBackoff: false)
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 1)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.status, .connected)
            await probe.fail()
            await store.refreshScheduler.refresh(bypassBackoff: false)
            let state = Diagnostics.shared.snapshot
            XCTAssertEqual(state.collectionCount, initial + 2)
            XCTAssertEqual(state.collections.last?.error, .rateLimited)
            XCTAssertEqual(state.collections.last?.status, .unavailable)
            await store.refreshScheduler.refresh(bypassBackoff: false)
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 2)
        }
    }

    @MainActor
    func testSharedSourceRecordsOneCollectionForMultipleAccountsAndGodPreflightFailure() async throws {
        try await withAsyncStore { store, root in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let connection = AccountConfig(provider: .snapshot, name: "ignored", method: .snapshotFile,
                location: root.appendingPathComponent("input.json").path)
            let source = SnapshotSource(connection: connection)
            store.snapshotSources = [source]
            store.accounts = ["a", "b"].map { id in
                var child = connection
                child.id = UUID(); child.sourceAccountID = id; child.snapshotSourceID = source.id
                return child
            }
            let rows: [[String: Any]] = ["a", "b"].map { ["id": $0, "status": "connected", "lastSuccessAt": Date().timeIntervalSince1970,
                "windows": [["id": "week", "remainingPercent": 75]]] }
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "accounts": rows]).write(to: URL(fileURLWithPath: connection.location))
            let initial = Diagnostics.shared.snapshot.collectionCount
            await store.refreshScheduler.refresh()
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 1)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.source, .json)
            store.cloudQuotaSources[source.id] = CloudQuotaSource(source: source, catalog: SnapshotCatalog(entries: []))
            await store.refreshScheduler.refresh()
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 2)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.source, .god)
            store.beforeSourceRefresh = { _ in .unauthorized }
            await store.refreshScheduler.refresh()
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 3)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.source, .god)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.error, .needsAuth)
            store.beforeSourceRefresh = nil
            store.cloudQuotaSources[source.id]?.catalog = nil
            await store.refreshScheduler.refresh()
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 4)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.error, .unavailable)
            store.cloudQuotaSources = [:]
            try FileManager.default.removeItem(atPath: connection.location)
            await store.refreshScheduler.refresh()
            XCTAssertEqual(Diagnostics.shared.snapshot.collectionCount, initial + 5)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.source, .json)
            XCTAssertEqual(Diagnostics.shared.snapshot.collections.last?.error, .invalidConfiguration)
        }
    }

    @MainActor
    func testFailedWidgetWritesAccumulateInReportWithoutReloadingAndRecoverOnRetry() async throws {
        try await withAsyncStore { store, _ in
            @MainActor func report() -> String {
                Diagnostics.shared.report(persistence: store.persistence, polling: store.refreshScheduler.diagnosticsPollingState)
            }
            func writeFailures(in report: String) -> Int? {
                report.split(whereSeparator: \.isWhitespace)
                    .first { $0.hasPrefix("write_failures=") }
                    .flatMap { Int($0.dropFirst("write_failures=".count)) }
            }
            let initial = Diagnostics.shared.snapshot
            let initialFailures = initial.widgetWriteFailures
            XCTAssertEqual(writeFailures(in: report()), initialFailures)
            XCTAssertEqual(Diagnostics().snapshot.widgetWriteFailures, 0, "Failure counts must remain process-local.")
            var fail = true, reloads = 0
            let publisher = WidgetSnapshotPublisher(write: { _ in
                if fail { throw NSError(domain: "private-widget-path-secret", code: 1) }
            }, reload: { reloads += 1 }, notificationCenter: NotificationCenter())
            let snapshot = TokenBarWidgetSnapshot(generatedAt: Date(), accounts: [])
            for offset in 1...2 {
                publisher.submit(snapshot)
                await publisher.flush()
                XCTAssertEqual(Diagnostics.shared.snapshot.widgetWriteFailures, initialFailures + offset)
                XCTAssertEqual(writeFailures(in: report()), initialFailures + offset)
                XCTAssertEqual(reloads, 0)
                XCTAssertEqual(Diagnostics.shared.snapshot.widgetReloads, initial.widgetReloads)
                XCTAssertEqual(Diagnostics.shared.snapshot.widgetDeferred, initial.widgetDeferred)
                XCTAssertFalse(report().contains("private-widget-path-secret"))
            }
            fail = false
            publisher.submit(snapshot)
            await publisher.flush()
            publisher.submit(snapshot)
            await publisher.flush()
            XCTAssertEqual(reloads, 1, "A failed write must remain retryable; the successful retry can be deduplicated.")
            XCTAssertEqual(writeFailures(in: report()), initialFailures + 2)
        }
    }

    @MainActor
    func testWidgetCountsActualReloadsAndDeferralsButNeverFailedOrDeduplicatedWrites() async {
        var fail = true, reloads = 0
        let deferredReload = expectation(description: "deferred reload actually fires")
        let publisher = WidgetSnapshotPublisher(write: { _ in
            if fail { throw TokenBarWidgetSnapshotError.unavailableFile }
        }, reload: {
            reloads += 1
            if reloads == 3 { deferredReload.fulfill() }
        }, notificationCenter: NotificationCenter())
        let first = TokenBarWidgetSnapshot(generatedAt: Date(), accounts: [])
        let initial = Diagnostics.shared.snapshot
        publisher.submit(first)
        await publisher.flush()
        XCTAssertEqual(Diagnostics.shared.snapshot.widgetReloads, initial.widgetReloads)
        fail = false
        publisher.submit(first)
        await publisher.flush()
        publisher.submit(first)
        await publisher.flush()
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(Diagnostics.shared.snapshot.widgetReloads, initial.widgetReloads + 1)
        // A lease renewal is written without requiring a visual change or structural reload.
        let account = TokenBarWidgetAccount(id: UUID(), email: "ignored@example.invalid", provider: "codex", plan: nil,
            status: .connected, observedAt: Date(), freshUntil: Date().addingTimeInterval(50), metrics: [])
        let visible = TokenBarWidgetSnapshot(generatedAt: Date(), accounts: [account])
        publisher.submit(visible)
        await publisher.flush()
        publisher.submit(visible)
        await publisher.flush()
        let state = Diagnostics.shared.snapshot
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(state.widgetReloads, initial.widgetReloads + 2)
        XCTAssertEqual(state.widgetDeferred, initial.widgetDeferred + 1)
        XCTAssertEqual(state.widgetMaxDelay, initial.widgetMaxDelay, "A planned delay is not an observed delay.")
        await fulfillment(of: [deferredReload], timeout: 35)
        withExtendedLifetime(publisher) {}
        XCTAssertEqual(Diagnostics.shared.snapshot.widgetReloads, initial.widgetReloads + 3)
        XCTAssertGreaterThanOrEqual(Diagnostics.shared.snapshot.widgetMaxDelay, WidgetSnapshotPublisher.minimumReloadInterval - 1)
    }

    @MainActor
    func testPollingReportTracksVisibilitySleepAndStopWithoutChangingTimers() throws {
        try withStore { store, _ in
            store.accounts = [AccountConfig(provider: .codex, name: "ignored", method: .localFile, location: "/ignored")]
            store.refreshSeconds = 10
            let scheduler = store.refreshScheduler
            scheduler.start()
            XCTAssertEqual(scheduler.diagnosticsPollingState.interval, 60)
            XCTAssertNotNil(scheduler.diagnosticsPollingState.nextPollIn)
            scheduler.setVisibility(panel: true, refreshIfNeeded: false)
            XCTAssertEqual(scheduler.diagnosticsPollingState.interval, 10)
            XCTAssertTrue(scheduler.diagnosticsPollingState.panelVisible)
            XCTAssertEqual(store.refreshScheduler.activeTimerCount, 2)
            scheduler.pauseForIdle()
            let paused = scheduler.diagnosticsPollingState
            XCTAssertTrue(paused.sleeping)
            XCTAssertFalse(paused.active)
            XCTAssertNil(paused.nextPollIn)
            scheduler.stop()
            let report = Diagnostics().report(persistence: store.persistence, polling: scheduler.diagnosticsPollingState)
            XCTAssertTrue(report.contains("active=false sleeping=false"))
            XCTAssertTrue(report.contains("visibility panel=true window=false"))
            XCTAssertEqual(store.refreshScheduler.activeTimerCount, 0)
        }
    }

    @MainActor
    private func withAsyncStore(client: ProviderClient = ProviderClient(), _ body: (AppStore, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.DiagnosticsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: root, client: client, startTimers: false, defaults: defaults)
        defer { store.stop() }
        try await body(store, root)
    }

    @MainActor
    private func withStore(_ body: (AppStore, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.DiagnosticsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer { store.stop() }
        try body(store, root)
    }
}

private actor DiagnosticsHTTPProbe {
    private var failed = false
    func fail() { failed = true }
    func read() throws -> Data {
        if failed { throw ProviderError.rateLimited(retryAfter: 60) }
        return try JSONSerialization.data(withJSONObject: ["id": "synthetic", "status": "connected", "lastSuccessAt": Date().timeIntervalSince1970,
            "windows": [["id": "week", "remainingPercent": 75]]])
    }
}
