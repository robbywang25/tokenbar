import AppKit
import Foundation
import SwiftUI
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class DesignRewriteTests: XCTestCase {
    private final class MockKeychain: CredentialKeychain, @unchecked Sendable {
        private let lock = NSLock()
        var credentials: [String: Data] = [:]
        var recoveries: [String: Data] = [:]

        func read(service: String, account: String?) throws -> Data {
            lock.lock(); defer { lock.unlock() }
            let key = service + ":" + (account ?? "")
            guard let data = credentials[key] else { throw ProviderError.needsAuth }
            return data
        }

        func update(_ data: Data, replacing original: Data, service: String, account: String?) throws {
            lock.lock(); defer { lock.unlock() }
            credentials[service + ":" + (account ?? "")] = data
        }

        func saveRecovery(_ data: Data, account: String) throws {
            lock.lock(); defer { lock.unlock() }
            recoveries[account] = data
        }

        func readRecovery(account: String) throws -> Data? {
            lock.lock(); defer { lock.unlock() }
            return recoveries[account]
        }

        func deleteRecovery(account: String) throws {
            lock.lock(); defer { lock.unlock() }
            recoveries.removeValue(forKey: account)
        }

        func recoveryRecords() throws -> [String: Data] {
            lock.lock(); defer { lock.unlock() }
            return recoveries
        }
    }

    @MainActor
    func testDemoExitRestoresCloudQuotaSourcesInGodProfile() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.DesignRewriteTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }

        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        let cloudSources = CloudQuotaSource.profileSources(directory: root)
        store.reloadProfile(StoreProfile(directory: root, defaults: defaults, cloudSources: cloudSources))
        XCTAssertTrue(store.snapshotSources.contains { $0.id == CloudQuotaSource.godID })
        XCTAssertTrue(store.snapshotSources.contains { $0.id == CloudQuotaSource.sharedID })

        store.loadDemo()
        XCTAssertTrue(store.snapshotSources.isEmpty)

        store.exitDemo()
        XCTAssertTrue(store.snapshotSources.contains { $0.id == CloudQuotaSource.godID })
        XCTAssertTrue(store.snapshotSources.contains { $0.id == CloudQuotaSource.sharedID })
    }

    func testClaudeProviderExtractsVerifiedEmailFromOAuthAccount() async throws {
        let now = Date(timeIntervalSince1970: 1_798_700_000)
        let authObject: [String: Any] = [
            "claudeAiOauth": [
                "accessToken": "sk-ant-oat01-validtoken1234567890",
                "accountUuid": "acc-claude-01"
            ],
            "oauthAccount": [
                "accountUuid": "acc-claude-01",
                "emailAddress": "claude.owner@example.com"
            ]
        ]
        let authBytes = try JSONSerialization.data(withJSONObject: authObject)
        let usageBytes = try JSONSerialization.data(withJSONObject: [
            "five_hour": ["utilization": 28.0, "resets_at": "2026-12-31T18:00:00Z"]
        ])
        let keychain = MockKeychain()
        keychain.credentials["Claude Code-credentials:"] = authBytes

        let client = ProviderClient(
            now: { now },
            credentialKeychain: keychain,
            httpReader: { _ in usageBytes }
        )
        let config = AccountConfig(provider: .claude, name: "Claude", method: .keychain, location: "Claude Code-credentials")
        let reading = try await client.fetch(config)
        XCTAssertEqual(reading.email, "claude.owner@example.com")
    }

    @MainActor
    func testGodAuthenticationAllowsEditingAndClearingOriginBeforeSignIn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var deletedKeys: [String] = []
        let storage = GodSessionStorage(
            read: { _ in throw ProviderError.needsAuth },
            write: { _, _ in },
            delete: { deletedKeys.append($0) }
        )
        let auth = GodAuthentication(directory: root, storage: storage)
        try auth.configure("https://typo-origin.example.com/")
        XCTAssertEqual(auth.connection?.origin, "https://typo-origin.example.com")
        let oldDigest = GodAuthentication.digest("https://typo-origin.example.com")

        try auth.configure(GodConnection.defaultOrigin)
        XCTAssertEqual(auth.connection?.origin, "https://god.robby.wang")
        XCTAssertTrue(deletedKeys.contains(oldDigest))

        try auth.clearConnection()
        XCTAssertNil(auth.connection)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("god-connection.json").path))
    }

    func testSyncJournalIgnoresCheckedAtOnlyDriftWhileCapturingSubstantiveChanges() throws {
        let observed = Date(timeIntervalSince1970: 1_798_700_000)
        let config = AccountConfig(provider: .codex, name: "Codex", method: .localFile, location: "/Users/example/.codex/auth.json")
        let initialReading = AccountReading(
            status: .connected,
            checkedAt: observed,
            lastSuccessAt: observed,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 72)],
            email: "dev@example.com"
        )
        var initialRecord = try GodSyncProjection.record(account: config, key: "local:one", reading: initialReading)
        if case .object(var fields) = initialRecord { fields["enabled"] = .bool(true); initialRecord = .object(fields) }

        var journal = GodSyncJournal(
            remote: GodSyncDocument(revision: 1, records: ["a:local:one": initialRecord]),
            baseline: ["a:local:one": initialRecord],
            pending: [:],
            initialized: true
        )

        var checkedLater = initialReading
        checkedLater.checkedAt = observed.addingTimeInterval(10)
        var driftRecord = try GodSyncProjection.record(account: config, key: "local:one", reading: checkedLater)
        if case .object(var fields) = driftRecord { fields["enabled"] = .bool(true); driftRecord = .object(fields) }

        journal.capture(["a:local:one": driftRecord], switches: true)
        XCTAssertTrue(journal.pending.isEmpty, "Advancing checkedAt alone must not schedule redundant sync writes.")

        var updatedQuota = checkedLater
        updatedQuota.lastSuccessAt = observed.addingTimeInterval(20)
        updatedQuota.windows = [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 65)]
        var substantiveRecord = try GodSyncProjection.record(account: config, key: "local:one", reading: updatedQuota)
        if case .object(var fields) = substantiveRecord { fields["enabled"] = .bool(true); substantiveRecord = .object(fields) }

        journal.capture(["a:local:one": substantiveRecord], switches: true)
        XCTAssertNotNil(journal.pending["a:local:one"])
    }

    @MainActor
    func testRemovingAccountCleansUpOrphanedOAuthRecoveryRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.DesignRewriteTests.Recovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }

        let keychain = MockKeychain()
        let location = CredentialLocation.keychain(service: "Claude Code-credentials", account: nil)
        let recoveryKey = OAuthCredentialCoordinator.recoveryAccount(kind: .claude, location: location)
        try keychain.saveRecovery(Data("pending-journal".utf8), account: recoveryKey)

        let client = ProviderClient(credentialKeychain: keychain, httpReader: { _ in Data() })
        let store = AppStore(directory: root, client: client, startTimers: false, defaults: defaults)
        let account = AccountConfig(provider: .claude, name: "Claude", method: .keychain, location: "Claude Code-credentials")
        store.accounts = [account]
        try store.storePersistence.save(store.accounts, name: "accounts.json")

        XCTAssertNil(store.accountRegistry.remove(account))
        for _ in 0..<20 where (try? keychain.readRecovery(account: recoveryKey)) != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(try keychain.readRecovery(account: recoveryKey))
    }

    func testPopoverPolicyHoldsPanelWhenPinned() {
        XCTAssertTrue(PopoverPolicy(signingInWithCode: false, fileExporterPresented: false, pinned: false).dismissesOnFocusLoss)
        XCTAssertFalse(PopoverPolicy(signingInWithCode: false, fileExporterPresented: false, pinned: true).dismissesOnFocusLoss)
    }

    func testWidgetPublisherDeduplicatesUnchangedSnapshotsWithinFreshLease() {
        let now = Date(timeIntervalSince1970: 1_798_700_000)
        let account = TokenBarWidgetAccount(
            id: UUID(),
            email: "user@example.com",
            provider: "Codex",
            plan: "Pro",
            status: .connected,
            observedAt: now,
            freshUntil: now.addingTimeInterval(120),
            metrics: [TokenBarWidgetMetric(id: "window-0", label: "每周", value: "74%", remainingPercent: 74)]
        )
        let first = TokenBarWidgetSnapshot(generatedAt: now, accounts: [account])
        let d1 = WidgetSnapshotPublisher.shouldPublish(first, previousDigests: nil, previousEarliestFreshUntil: nil, at: now)
        XCTAssertTrue(d1.publish)
        XCTAssertTrue(d1.visualChange)

        let tenSecondsLater = now.addingTimeInterval(10)
        var refreshedSame = account
        refreshedSame.observedAt = tenSecondsLater
        refreshedSame.freshUntil = tenSecondsLater.addingTimeInterval(120)
        let second = TokenBarWidgetSnapshot(generatedAt: tenSecondsLater, accounts: [refreshedSame])
        let d2 = WidgetSnapshotPublisher.shouldPublish(second, previousDigests: d1.digests, previousEarliestFreshUntil: d1.earliestFreshUntil, at: tenSecondsLater)
        XCTAssertFalse(d2.publish, "Identical visible metrics with >45s remaining lease should skip disk write & WidgetCenter reload.")

        let nearExpiry = now.addingTimeInterval(85)
        var leaseRenewed = account
        leaseRenewed.observedAt = nearExpiry
        leaseRenewed.freshUntil = nearExpiry.addingTimeInterval(120)
        let third = TokenBarWidgetSnapshot(generatedAt: nearExpiry, accounts: [leaseRenewed])
        let d3 = WidgetSnapshotPublisher.shouldPublish(third, previousDigests: d2.digests, previousEarliestFreshUntil: d2.earliestFreshUntil, at: nearExpiry)
        XCTAssertTrue(d3.publish, "Approaching lease expiry must extend widget freshness before turning stale.")
        XCTAssertFalse(d3.visualChange)
    }

    @MainActor
    func testSettingsDestinationOnWideTabShrinksWithoutOverflow() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBar.DesignRewriteTests.Layout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }

        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        let panel = DashboardPanelState()
        panel.availableScreenSize = CGSize(width: 1200, height: 820)
        panel.section = .calendar
        var observedSizes: [CGSize] = []
        let host = NSHostingView(rootView: DashboardView(store: store, panel: panel, initialSection: .calendar) { size in
            observedSizes.append(size)
        })
        host.frame = NSRect(origin: .zero, size: DashboardSection.calendar.panelSize(available: panel.availableScreenSize))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize, CGSize(width: 980, height: 770))
    }
}
