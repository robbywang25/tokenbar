import Foundation
import XCTest
@testable import TokenBar

final class GodSyncTests: XCTestCase {
    func testBoundedSyncBatchesKeepLayoutTogetherAndNeverLoseAnOversizedRecord() throws {
        let settings = ["s:enabledAccounts", "s:menuBarNoticePreferences", "p:calendarTimeZone"]
        var changes = Dictionary(uniqueKeysWithValues: settings.map { ($0, SyncJSON.object(["value": .string($0)])) })
        for index in 0...5 {
            changes["h:local:\(index)"] = .object(["payload": .string(String(repeating: "x", count: index == 3 ? 5_000 : 700))])
        }
        var journal = GodSyncJournal(pending: changes, initialized: true)
        var document = GodSyncDocument()
        var batches = 0
        while !journal.pending.isEmpty && batches < 10 {
            let patch = journal.patch(targetBytes: 1800)
            XCTAssertFalse(patch.operations.isEmpty)
            if batches == 0 { XCTAssertTrue(Set(settings).isSubset(of: Set(patch.operations.map(\.key)))) }
            if try JSONEncoder().encode(patch).count > 1800 {
                XCTAssertEqual(patch.operations.map(\.key), ["h:local:3"])
            }
            for op in patch.operations {
                XCTAssertNil(document.records[op.key])
                document.records[op.key] = op.value
            }
            document.revision += 1
            XCTAssertTrue(journal.acknowledge(patch, document: document))
            batches += 1
        }
        XCTAssertGreaterThan(batches, 1)
        XCTAssertEqual(document.records, changes)
        XCTAssertTrue(journal.pending.isEmpty)
    }

    func testAuthoritativeReadbackRetiresLostResponseButPreservesUnconfirmedEdits() {
        let key = "a:god:fixture"
        let observed = syncAccount(enabled: true, observed: 200)
        var journal = GodSyncJournal(pending: [key: observed, "a:local:deleted": .null,
            "p:refreshSeconds": preference("refreshSeconds", .number(30))], initialized: true)
        journal.rebase(GodSyncDocument(revision: 3, records: [key: observed,
            "p:refreshSeconds": preference("refreshSeconds", .number(15))]), switches: true)
        journal.reconcileConfirmedRecords(switches: true)
        XCTAssertNil(journal.pending[key])
        XCTAssertEqual(journal.pending["a:local:deleted"], .null)
        XCTAssertEqual(journal.pending["p:refreshSeconds"]?["value"], .number(30))
    }

    @MainActor
    func testConflictUsesReturnedRevisionInsteadOfRefetchingIt() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        backend.injectConflict = true
        let reads = backend.syncReads
        workspace.store.updateRefreshInterval(30)
        await workspace.synchronize()
        XCTAssertEqual(backend.syncReads - reads, 1, "The 409 already returned the authoritative document")
        XCTAssertEqual(workspace.pendingRecordCount, 0)
        XCTAssertEqual(backend.documents[fixture.userID]?.records["p:refreshSeconds"]?["value"], .number(30))
        XCTAssertNil(workspace.syncMessage)
    }

    func testSyncProgressDistinguishesPendingEditsBackoffAndConfirmedSuccess() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-12T23:59:50Z"))
        let retry = now.addingTimeInterval(30)
        let blocked = GodSyncProgress(syncing: false, pending: 28, lastSynced: now, retryAt: retry, now: now, calendar: calendar)
        XCTAssertEqual(blocked.title, "待同步 28 项")
        XCTAssertEqual(blocked.nextAttempt, "下次尝试 12/13 00:00:20")
        XCTAssertTrue(blocked.retryPending)
        let active = GodSyncProgress(syncing: true, pending: 28, lastSynced: now, retryAt: retry, now: retry, calendar: calendar)
        XCTAssertFalse(active.retryPending)
        XCTAssertNil(active.nextAttempt)
        XCTAssertEqual(active.title, "正在同步…")
        let synced = GodSyncProgress(syncing: false, pending: 0, lastSynced: retry, retryAt: nil, now: retry, calendar: calendar)
        XCTAssertEqual(synced.title, "上次同步 00:00:20")
    }

    @MainActor
    func testQuotaReadAndSyncFailuresAreIndependentAndQueueSurvivesRestart() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let first = fixture.workspace()
        await first.authentication.restore()
        XCTAssertEqual(first.pendingRecordCount, 0)
        backend.rejectSyncData = true
        first.store.setCalendarTimeZone("Asia/Tokyo")
        await first.synchronize()
        XCTAssertGreaterThan(first.pendingRecordCount, 0)
        XCTAssertEqual(first.syncMessage, GodError.syncRejected.localizedDescription)
        backend.quotaStatus = 502
        await first.store.refreshScheduler.refresh()
        XCTAssertNotNil(first.quotaMessage)
        XCTAssertEqual(first.syncMessage, GodError.syncRejected.localizedDescription)
        first.stop()
        backend.rejectSyncData = false
        let restarted = fixture.workspace()
        defer { restarted.stop() }
        await restarted.authentication.restore()
        XCTAssertEqual(restarted.pendingRecordCount, 0)
        XCTAssertEqual(backend.documents[fixture.userID]?.records["p:calendarTimeZone"]?["value"], .string("Asia/Tokyo"))
        XCTAssertNotNil(restarted.quotaMessage)
        XCTAssertNil(restarted.syncMessage)
        backend.quotaStatus = 200
        await restarted.store.refreshScheduler.refresh()
        XCTAssertNil(restarted.quotaMessage)
        restarted.authentication.signOut()
        XCTAssertFalse(restarted.syncIsAvailable)
        XCTAssertEqual(restarted.pendingRecordCount, 0)
        XCTAssertNil(restarted.syncRetryAt)
    }

    @MainActor
    func testOldNoticePayloadRetainsThresholdsAndMalformedRulesCannotPartiallyApply() throws {
        let fixture = try SyncFixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        let store = workspace.store
        var local = store.insightPreferences
        local.thresholds = [46, 8]
        local.expiryHours = 6
        store.storeInsights.updateInsightPreferences(local)
        var old = NoticePreferences()
        old.resetHours = 2
        let payload = try SyncJSON.encode(old)
        let records: [String: SyncJSON] = [
            "s:menuBarNoticePreferences": .object(["value": payload]),
            "s:quotaInsightPreferences": .object(["value": try SyncJSON.encode(QuotaInsightPreferences())])
        ]
        try store.storeCloudSync.applyCloudRecords(records, switches: true)
        XCTAssertEqual(store.insightPreferences, local)
        XCTAssertEqual(store.noticePreferences, old)
        var broken = try XCTUnwrap(payload.object)
        broken["thresholds"] = .array([.number(74), .number(74)])
        broken["newCycle"] = .bool(true)
        XCTAssertThrowsError(try store.storeCloudSync.applyCloudRecords([
            "s:menuBarNoticePreferences": .object(["value": .object(broken)])
        ], switches: true))
        XCTAssertEqual(store.noticePreferences, old)
        XCTAssertEqual(store.insightPreferences, local)
    }

    func testAcknowledgementMustMatchPersistedProjectionAndRetainsNewerEdits() {
        let key = "a:god:fixture"
        let accepted = syncAccount(enabled: true, observed: 100)
        var object = accepted.object!
        var reading = object["reading"]!.object!
        reading["category"] = .string("coding")
        object["reading"] = .object(reading)
        var journal = GodSyncJournal(pending: [key: .object(object)], initialized: true)
        let patch = journal.patch()
        XCTAssertEqual(patch.operations.first?.value, accepted)
        journal.acknowledge(patch, document: GodSyncDocument(revision: 1, records: [key: accepted]))
        XCTAssertTrue(journal.pending.isEmpty, "A trimmed legacy projection must not be sent forever")

        journal.pending[key] = accepted
        let next = journal.patch()
        journal.acknowledge(next, document: GodSyncDocument(revision: 2, records: [:]))
        XCTAssertEqual(journal.pending[key], accepted, "An empty success response cannot acknowledge a missing record")
        journal.pending[key] = syncAccount(enabled: false, observed: 110)
        journal.acknowledge(next, document: GodSyncDocument(revision: 2, records: [key: accepted]))
        XCTAssertEqual(journal.pending[key]?["enabled"], .bool(false))
    }

    @MainActor
    func testServerReturning200WithoutRecordKeepsQueueAndDoesNotReportSuccess() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        let synced = try XCTUnwrap(workspace.lastSynced)
        workspace.now = { synced.addingTimeInterval(30) }
        workspace.store.updateRefreshInterval(60)
        backend.ignorePatch = true
        await workspace.synchronize()
        XCTAssertEqual(workspace.lastSynced, synced)
        XCTAssertNotNil(workspace.syncMessage)
        let retry = try XCTUnwrap(workspace.syncRetryAt)
        workspace.now = { retry }
        backend.ignorePatch = false
        await workspace.synchronize()
        XCTAssertEqual(backend.documents[fixture.userID]?.records["p:refreshSeconds"]?["value"], .number(60))
        XCTAssertNil(workspace.syncMessage)
    }

    @MainActor
    func testNoticeRulesSyncAcrossClientsAndLocalFilteringStaysPrivate() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let a = try SyncFixture(), b = try SyncFixture()
        defer { a.remove(); b.remove(); SyncURLProtocol.handler = nil }
        let source = a.workspace(), target = b.workspace()
        defer { source.stop(); target.stop() }
        await source.authentication.restore()
        await target.authentication.restore()
        var recipient = target.store.insightPreferences
        recipient.codingOnly = true
        recipient.filter = .favorites
        recipient.favorites = [try XCTUnwrap(target.store.accounts.first).id]
        let writes = target.journalWriteCount
        target.store.storeInsights.updateInsightPreferences(recipient)
        XCTAssertEqual(target.journalWriteCount, writes)
        let original = source.journalWriteCount
        var rules = source.store.insightPreferences
        rules.thresholds = [35, 15, 5]
        rules.expiryHours = 48
        source.store.storeInsights.updateInsightPreferences(rules)
        XCTAssertGreaterThan(source.journalWriteCount, original, "Save an intent before the next scheduled sync")
        await source.synchronize()
        let payload = try XCTUnwrap(backend.documents[a.userID]?.records["s:menuBarNoticePreferences"]?["value"])
        XCTAssertEqual(payload["thresholds"], .array([.number(35), .number(15), .number(5)]))
        XCTAssertEqual(payload["expiryHours"], .number(48))
        for key in ["favorites", "filter", "codingOnly", "localQuotaHistoryEnabled", "readAt"] {
            XCTAssertNil(payload[key], key)
        }
        await target.synchronize()
        recipient.thresholds = [35, 15, 5]
        recipient.expiryHours = 48
        XCTAssertEqual(target.store.insightPreferences, recipient)
        target.setSyncSwitches(false)
        rules.thresholds = [11]
        source.store.storeInsights.updateInsightPreferences(rules)
        await source.synchronize()
        await target.synchronize()
        XCTAssertEqual(target.store.insightPreferences, recipient)
    }

    @MainActor
    func testMissingAccountFileCannotImplicitlyDeleteLocalReplicasDuringCatalogRediscovery() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let first = fixture.workspace()
        await first.authentication.restore()
        let source = fixture.root.appendingPathComponent("offline.json")
        try JSONSerialization.data(withJSONObject: ["id": "offline", "status": "connected",
            "lastSuccessAt": Date().timeIntervalSince1970, "profile": ["email": "other@example.test"],
            "windows": [["id": "weekly", "remainingPercent": 54]]]).write(to: source)
        let local = AccountConfig(provider: .snapshot, name: "Other", method: .snapshotFile, location: source.path)
        try await first.store.accountRegistry.connect(local)
        await first.synchronize()
        let key = first.store.storeCloudSync.cloudKey(local)
        let recordKey = "a:" + key
        let before = try XCTUnwrap(backend.documents[fixture.userID]?.records[recordKey])
        XCTAssertNotEqual(before, .null)
        first.stop()
        let file = fixture.profileDirectory().appendingPathComponent("accounts.json")
        try FileManager.default.removeItem(at: file)

        let restored = fixture.workspace()
        defer { restored.stop() }
        await restored.authentication.restore()
        XCTAssertNil(restored.syncMessage)
        XCTAssertEqual(backend.documents[fixture.userID]?.records[recordKey], before)
        let replica = try XCTUnwrap(restored.store.accounts.first { restored.store.storeCloudSync.cloudKey($0) == key })
        XCTAssertEqual(replica.snapshotSourceID, restored.store.syncedSourceID)
        XCTAssertNotEqual(replica.location, source.path)
        XCTAssertEqual(restored.store.readings[replica.id]?.windows.first?.remainingPercent, 54)

        // A deliberate removal after recovery remains an ordinary edit.
        XCTAssertNil(restored.store.accountRegistry.remove(replica))
        await restored.synchronize()
        XCTAssertEqual(backend.documents[fixture.userID]?.records[recordKey], .null)
    }

    @MainActor
    func testDeferredWorkspaceRestoreOnlyBeginsOnceDemoCloses() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace(startInDemo: true)
        defer { workspace.stop() }
        XCTAssertNil(workspace.authentication.connection)
        XCTAssertTrue(workspace.store.isDemo)
        XCTAssertTrue(backend.documents.isEmpty)
        workspace.store.exitDemo()
        await workspace.store.refreshScheduler.refresh()
        XCTAssertEqual(workspace.store.directory.path, fixture.profileDirectory().path)
        XCTAssertEqual(workspace.store.accounts.map(\.sourceAccountID), ["claude-1"])
        XCTAssertTrue(workspace.authentication.hasSession)
    }

    @MainActor
    func testRecordRejectionExplainsWhyChangesArePendingAndRetriesTheEdit() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        backend.rejectSyncData = true
        workspace.store.updateRefreshInterval(30)
        await workspace.synchronize()
        XCTAssertTrue(workspace.syncMessage?.contains("数据格式") == true)
        XCTAssertNotEqual(backend.documents[fixture.userID]?.records["p:refreshSeconds"]?["value"], .number(30))
        let retry = try XCTUnwrap(workspace.syncRetryAt)
        workspace.now = { retry }
        backend.rejectSyncData = false
        await workspace.synchronize()
        XCTAssertNil(workspace.syncMessage)
        XCTAssertEqual(backend.documents[fixture.userID]?.records["p:refreshSeconds"]?["value"], .number(30))
    }

    func testReplicaAndConflictResolutionPreserveOriginalSourceTime() throws {
        let account = AccountConfig(provider: .snapshot, name: "Offline", method: .snapshotFile, location: "/fixture")
        let now = Date(timeIntervalSince1970: 1_793_145_600)
        func record(success: Double, source: Double?) throws -> SyncJSON {
            let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now.addingTimeInterval(success),
                credits: 15, sourceCollectedAt: source.map(now.addingTimeInterval), sourceCollectedAtPresent: true)
            return try GodSyncProjection.record(account: account, key: "local:test", reading: reading)
        }
        let key = "a:local:test"
        let replay = try record(success: 0, source: -600)
        let recent = try record(success: -120, source: -150)
        let invalid = try record(success: 0, source: nil)
        XCTAssertEqual(try GodSyncProjection.portableAccount(replay)["sourceCollectedAt"], .number(now.timeIntervalSince1970 - 600))
        XCTAssertEqual(try GodSyncProjection.portableAccount(invalid)["sourceCollectedAt"], .null)
        for (local, remote) in [(replay, recent), (recent, replay), (recent, invalid)] {
            var journal = GodSyncJournal(pending: [key: local], initialized: true)
            journal.rebase(GodSyncDocument(revision: 1, records: [key: remote]), switches: true)
            XCTAssertEqual(journal.pending[key]?["reading"], recent["reading"])
        }
    }

    @MainActor
    func testDemoCannotReplaceRealProfileInPeriodicSync() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace()
        defer { workspace.stop() }
        await workspace.authentication.restore()
        let original = try XCTUnwrap(backend.documents[fixture.userID])
        let accounts = workspace.store.accounts
        let writes = workspace.journalWriteCount
        XCTAssertFalse(accounts.isEmpty)

        workspace.store.loadDemo()
        workspace.store.setCalendarTimeZone("Asia/Singapore")
        XCTAssertThrowsError(try workspace.store.storeCloudSync.exportCloudRecords())
        await workspace.synchronize()
        XCTAssertEqual(backend.documents[fixture.userID]?.revision, original.revision)
        XCTAssertEqual(backend.documents[fixture.userID]?.records, original.records)
        XCTAssertEqual(workspace.journalWriteCount, writes)
        XCTAssertNil(workspace.syncRetryAt)

        workspace.store.exitDemo()
        XCTAssertEqual(workspace.store.accounts, accounts)
        workspace.store.updateRefreshInterval(30)
        await workspace.synchronize()
        XCTAssertEqual(backend.documents[fixture.userID]?.records["p:refreshSeconds"]?["value"], .number(30))
    }

    @MainActor
    func testJournalLoadingRunsOffMainAndAllowsMainActorWork() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let heartbeat = expectation(description: "main actor ran during journal loading")
        let workspace = fixture.workspace { file in
            XCTAssertFalse(Thread.isMainThread, "file validation, reading and decoding must run off the main thread")
            let gate = DispatchSemaphore(value: 0)
            Task { @MainActor in heartbeat.fulfill(); gate.signal() }
            XCTAssertEqual(gate.wait(timeout: .now() + 1), .success, "main actor must remain responsive while loading")
            return GodSyncJournalLoader.load(file)
        }
        defer { workspace.stop() }
        await workspace.authentication.restore()
        await fulfillment(of: [heartbeat], timeout: 3)
        XCTAssertTrue(workspace.authentication.hasSession)
        XCTAssertFalse(workspace.store.accounts.isEmpty)
    }

    func testJournalFileLoaderReadsSyntheticJournalAndPreservesFailedFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sync-journal.json")
        let missing = GodSyncJournalLoader.load(file)
        XCTAssertEqual(missing.journal, GodSyncJournal()); XCTAssertFalse(missing.existed); XCTAssertFalse(missing.failed)
        let journal = GodSyncJournal(remote: GodSyncDocument(revision: 12, records: [
            "p:refreshSeconds": preference("refreshSeconds", .number(15))]),
            pending: ["p:calendarTimeZone": preference("calendarTimeZone", .string("UTC"))], initialized: true)
        let bytes = try JSONEncoder().encode(journal)
        try bytes.write(to: file)
        let loaded = GodSyncJournalLoader.load(file)
        XCTAssertEqual(loaded.journal, journal); XCTAssertTrue(loaded.existed); XCTAssertFalse(loaded.failed)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        for invalid in [Data("{broken".utf8), try JSONEncoder().encode(GodSyncJournal(remote: GodSyncDocument(schemaVersion: 99)))] {
            try invalid.write(to: file)
            let failed = GodSyncJournalLoader.load(file)
            XCTAssertTrue(failed.failed); XCTAssertEqual(failed.journal, GodSyncJournal())
            XCTAssertEqual(try Data(contentsOf: file), invalid, "failed loads preserve the original journal")
        }
        // A sparse file exercises the real 64 MiB boundary without a large allocation.
        let largeFile = directory.appendingPathComponent("oversize.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: largeFile.path, contents: nil))
        let handle = try FileHandle(forWritingTo: largeFile)
        try handle.truncate(atOffset: UInt64(GodSyncJournalLoader.maximumBytes + 1)); try handle.close()
        XCTAssertTrue(GodSyncJournalLoader.load(largeFile).failed)
        XCTAssertEqual(try largeFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, GodSyncJournalLoader.maximumBytes + 1)
        try bytes.write(to: file)
        let link = directory.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertTrue(GodSyncJournalLoader.load(link).failed)
        XCTAssertTrue(GodSyncJournalLoader.load(directory).failed)
    }

    @MainActor
    func testCorruptJournalActivationPreservesFileAndDisablesJournalWrites() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let profile = fixture.profileDirectory()
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let file = profile.appendingPathComponent("sync-journal.json"), original = Data("{broken".utf8)
        try original.write(to: file)
        let workspace = fixture.workspace(); defer { workspace.stop() }
        await workspace.authentication.restore()
        XCTAssertEqual(workspace.store.directory.path, profile.path)
        XCTAssertEqual(workspace.syncMessage, "本机同步记录未能读取，原文件已保留。")
        workspace.setSyncSwitches(false)
        await workspace.synchronize()
        XCTAssertTrue(workspace.syncSwitches)
        XCTAssertEqual(workspace.journalWriteCount, 0)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    @MainActor
    func testLogoutDuringJournalLoadCannotRestoreOldProfile() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let started = expectation(description: "journal load started"), gate = DispatchSemaphore(value: 0)
        let workspace = fixture.workspace { file in
            started.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            return GodSyncJournalLoader.load(file)
        }
        defer { gate.signal(); workspace.stop() }
        let restore = Task { await workspace.authentication.restore() }
        await fulfillment(of: [started], timeout: 3)
        workspace.store.loadDemo()
        XCTAssertFalse(workspace.store.isDemo, "A pending sign-in must not replace a visible demo with real accounts.")
        workspace.authentication.signOut()
        gate.signal(); await restore.value
        XCTAssertNil(workspace.authentication.user)
        XCTAssertEqual(workspace.store.directory, fixture.root)
        XCTAssertTrue(workspace.store.accounts.isEmpty)
        XCTAssertNil(workspace.syncMessage); XCTAssertNil(workspace.lastSynced)
        XCTAssertEqual(workspace.journalWriteCount, 0)
    }

    @MainActor
    func testOldJournalResultCannotOverwriteNewProfile() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let oldDirectory = fixture.profileDirectory()
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
        let oldFile = oldDirectory.appendingPathComponent("sync-journal.json"), corrupt = Data("{broken".utf8)
        try corrupt.write(to: oldFile)
        let started = expectation(description: "old journal load started"), gate = DispatchSemaphore(value: 0)
        let workspace = fixture.workspace { file in
            if file == oldFile {
                started.fulfill()
                XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
            }
            return GodSyncJournalLoader.load(file)
        }
        defer { gate.signal(); workspace.stop() }
        let oldRestore = Task { await workspace.authentication.restore() }
        await fulfillment(of: [started], timeout: 3)
        workspace.authentication.signOut()
        let token = GodToken(accessToken: "synthetic-access-" + SyncFixture.otherID,
            refreshToken: "synthetic-refresh-" + SyncFixture.otherID, expiresAt: Date().addingTimeInterval(300),
            configuration: SyncFixture.configuration, user: GodUser(id: SyncFixture.otherID, label: "Fixture user", quotaAccess: false))
        fixture.tokenBytes = try JSONEncoder().encode(token)
        await workspace.authentication.restore()
        let newDirectory = workspace.store.directory
        XCTAssertNotEqual(newDirectory.path, fixture.root.path); XCTAssertNotEqual(newDirectory.path, oldDirectory.path)
        XCTAssertEqual(workspace.authentication.user?.id, SyncFixture.otherID)
        let writes = workspace.journalWriteCount
        gate.signal(); await oldRestore.value
        XCTAssertEqual(workspace.store.directory, newDirectory)
        XCTAssertEqual(workspace.journalWriteCount, writes)
        XCTAssertNil(workspace.syncMessage, "an obsolete corrupt journal must not poison the new profile")
        XCTAssertEqual(try Data(contentsOf: oldFile), corrupt)
        await workspace.synchronize()
        XCTAssertNil(workspace.syncMessage)
        // The fixture owns both synthetic preference domains used by this test.
        let suite = "wang.robby.tokenbar.god." + GodAuthentication.digest(newDirectory.path)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func testDeviceGrantAndConfigurationRejectForeignOriginsAndUnexpectedAuthority() throws {
        let config = SyncFixture.configuration
        try config.validate(origin: SyncFixture.origin)
        var broadened = config; broadened.scopes.append("god.mobile.account.write")
        XCTAssertThrowsError(try broadened.validate(origin: SyncFixture.origin))
        var foreign = config; foreign.apiURL = "https://another.example.test/api/tokenbar/v1"
        XCTAssertThrowsError(try foreign.validate(origin: SyncFixture.origin))
        let grant = GodDeviceGrant(device_code: "synthetic-device-secret", user_code: "TEST-CODE",
            verification_uri: config.issuer + "/consent/openid/device-authorization", expires_in: 600, interval: 5)
        try grant.validate(issuer: config.issuer)
        var bad = grant; bad.verification_uri_complete = "https://another.example.test/?user_code=TEST-CODE"
        XCTAssertThrowsError(try bad.validate(issuer: config.issuer))
        bad = grant; bad.verification_uri_complete = grant.verification_uri + "?user_code=WRONG-CODE"
        XCTAssertThrowsError(try bad.validate(issuer: config.issuer))
        XCTAssertThrowsError(try GodHTTP.origin("http://workbench.example.test"))
        XCTAssertThrowsError(try GodHTTP.origin("https://user:secret@workbench.example.test"))
        XCTAssertEqual(String(data: GodHTTP.form(["value": "a+b&c=d e"]), encoding: .utf8), "value=a%2Bb%26c%3Dd%20e")
    }

    func testJournalRebasesIndependentEditsAndKeepsNewerChangesDuringAcknowledgement() throws {
        let first = preference("refreshSeconds", .number(10)), newer = preference("refreshSeconds", .number(15))
        var journal = GodSyncJournal(remote: GodSyncDocument(), baseline: ["p:refreshSeconds": first], initialized: true)
        journal.capture(["p:refreshSeconds": newer], switches: true)
        let remote = GodSyncDocument(revision: 3, records: ["p:calendarTimeZone": preference("calendarTimeZone", .string("UTC"))])
        journal.rebase(remote, switches: true)
        let request = journal.patch()
        XCTAssertEqual(request.baseRevision, 3)
        XCTAssertEqual(request.operations.map(\.key), ["p:refreshSeconds"])
        journal.capture(["p:refreshSeconds": preference("refreshSeconds", .number(30))], switches: true)
        journal.acknowledge(request, document: GodSyncDocument(revision: 4, records: [:]))
        XCTAssertEqual(journal.pending["p:refreshSeconds"]?["value"], .number(30))
    }

    func testHistoryMergeDeduplicatesAndDoesNotCrossIdentityEpochs() throws {
        func history(_ time: Double, epoch: String) -> SyncJSON {
            .object(["kind": .string("history"), "accountID": .string("god:claude-1"), "epoch": .string(epoch),
                     "events": .array([.object(["id": .string("week"), "label": .string("每周"), "group": .string("default"), "resetsAt": .number(time)])])])
        }
        let a = history(100, epoch: "same"), b = history(200, epoch: "same")
        let union = GodSyncJournal.mergeHistory(local: a, remote: b)
        XCTAssertEqual(union["events"]?.array?.count, 2)
        XCTAssertEqual(GodSyncJournal.mergeHistory(local: union, remote: a)["events"]?.array?.count, 2)
        XCTAssertEqual(GodSyncJournal.mergeHistory(local: a, remote: history(200, epoch: "other")), a)
    }

    func testRecoveryPreservesQueuedIntentAndOnlySkipsImplicitLocalDeletions() {
        let key = "a:local:one", explicit = "a:local:two"
        let previous = [key: syncAccount(enabled: true, observed: 100), "p:refreshSeconds": preference("refreshSeconds", .number(15))]
        var missing = GodSyncJournal(baseline: previous, pending: [explicit: .null], initialized: true)
        var empty = missing
        missing.forgetMissingLocalBindings()
        let remaining = ["p:refreshSeconds": preference("refreshSeconds", .number(30))]
        missing.capture(remaining, switches: true)
        empty.capture(remaining, switches: true)
        XCTAssertNil(missing.pending[key])
        XCTAssertEqual(empty.pending[key], .null)
        XCTAssertEqual(missing.pending[explicit], .null)
        XCTAssertEqual(missing.pending["p:refreshSeconds"], remaining["p:refreshSeconds"])
    }

    func testReadingOnlyAccountRebaseUsesRemoteSwitchAndPersistsExplicitEdits() throws {
        let key = "a:god:fixture"
        let initial = syncAccount(enabled: true, observed: 100)
        var journal = GodSyncJournal(remote: GodSyncDocument(revision: 1, records: [key: initial]), baseline: [key: initial], initialized: true)
        journal.capture([key: syncAccount(enabled: true, observed: 200)], switches: true)
        XCTAssertTrue(journal.enabledEdits.isEmpty)
        journal.rebase(GodSyncDocument(revision: 2, records: [key: syncAccount(enabled: false, observed: 100)]), switches: true)
        XCTAssertEqual(journal.patch().operations.first?.value["enabled"], .bool(false))
        XCTAssertEqual(journal.patch().operations.first?.value["reading"]?["lastSuccessAt"], .number(200))

        journal = GodSyncJournal(remote: GodSyncDocument(revision: 1, records: [key: initial]), baseline: [key: initial], initialized: true)
        journal.capture([key: syncAccount(enabled: false, observed: 200)], switches: true)
        XCTAssertEqual(journal.enabledEdits, [key])
        var restored = try JSONDecoder().decode(GodSyncJournal.self, from: JSONEncoder().encode(journal))
        restored.rebase(GodSyncDocument(revision: 3, records: [key: initial]), switches: true)
        XCTAssertEqual(restored.patch().operations.first?.value["enabled"], .bool(false), "an actual local switch edit survives rebase and restart")
    }

    func testReturningSwitchToSyncedValueDropsEditIntent() {
        let key = "a:god:fixture", initial = syncAccount(enabled: true, observed: 100)
        var journal = GodSyncJournal(remote: GodSyncDocument(revision: 1, records: [key: initial]), baseline: [key: initial], initialized: true)
        journal.capture([key: syncAccount(enabled: false, observed: 100)], switches: true)
        XCTAssertEqual(journal.enabledEdits, [key])
        journal.capture([key: syncAccount(enabled: true, observed: 200)], switches: true)
        XCTAssertTrue(journal.enabledEdits.isEmpty)
        journal.rebase(GodSyncDocument(revision: 2, records: [key: syncAccount(enabled: false, observed: 100)]), switches: true)
        XCTAssertEqual(journal.patch().operations.first?.value["enabled"], .bool(false))
        XCTAssertEqual(journal.patch().operations.first?.value["reading"]?["lastSuccessAt"], .number(200))
    }

    func testDisablingSwitchSyncSanitizesQueuedAccountAtEveryBoundary() throws {
        let key = "a:god:fixture", initial = syncAccount(enabled: true, observed: 100)
        var queued = GodSyncJournal(remote: GodSyncDocument(revision: 1, records: [key: initial]), baseline: [key: initial], initialized: true)
        queued.capture([key: syncAccount(enabled: false, observed: 200), "s:showsAgentPrefix": preference("showsAgentPrefix", .bool(false))], switches: true)
        XCTAssertEqual(queued.enabledEdits, [key])
        XCTAssertEqual(queued.patch(switches: false).operations.map(\.key), [key])
        XCTAssertEqual(queued.patch(switches: false).operations.first?.value["enabled"], .bool(true))
        var captured = queued
        captured.capture([key: syncAccount(enabled: false, observed: 200)], switches: false)
        var rebased = queued
        rebased.rebase(queued.remote, switches: false)
        queued.discardSwitchEdits()
        for journal in [queued, captured, rebased] {
            XCTAssertTrue(journal.enabledEdits.isEmpty)
            XCTAssertNil(journal.pending["s:showsAgentPrefix"])
            XCTAssertEqual(journal.pending[key]?["enabled"], .bool(true))
            XCTAssertEqual(journal.pending[key]?["reading"]?["lastSuccessAt"], .number(200))
        }
        let remote = GodSyncDocument(revision: 2, records: [key: syncAccount(enabled: false, observed: 150)])
        queued.rebase(remote, switches: true)
        XCTAssertEqual(queued.patch().operations.first?.value["enabled"], .bool(false), "opt-in must not resurrect discarded switch intent")
    }

    func testLegacyJournalLoadsWithoutFieldIntentAndKeepsQueuedReadings() throws {
        let key = "a:god:fixture", initial = syncAccount(enabled: true, observed: 100)
        let journal = GodSyncJournal(remote: GodSyncDocument(revision: 1, records: [key: initial]),
            baseline: [key: initial], pending: [key: syncAccount(enabled: true, observed: 200)], initialized: true)
        var legacy = try XCTUnwrap(SyncJSON.encode(journal).object)
        legacy.removeValue(forKey: "enabledEdits")
        var restored = try SyncJSON.object(legacy).decode(GodSyncJournal.self)
        restored.rebase(GodSyncDocument(revision: 2, records: [key: syncAccount(enabled: false, observed: 100)]), switches: true)
        XCTAssertEqual(restored.patch().operations.first?.value["enabled"], .bool(false))
        XCTAssertEqual(restored.patch().operations.first?.value["reading"]?["lastSuccessAt"], .number(200))
        legacy["pending"] = .object([key: syncAccount(enabled: false, observed: 200)])
        restored = try SyncJSON.object(legacy).decode(GodSyncJournal.self)
        XCTAssertEqual(restored.enabledEdits, [key], "legacy queued disables still load as edits")
    }

    func testReadingOnlyRebaseHonorsLegacyEnabledAccountSwitch() {
        let key = "a:god:fixture", initial = syncAccount(enabled: true, observed: 100)
        var journal = GodSyncJournal(remote: GodSyncDocument(revision: 1, records: [key: initial]), baseline: [key: initial], initialized: true)
        journal.capture([key: syncAccount(enabled: true, observed: 200)], switches: true)
        var legacy = initial.object!; legacy.removeValue(forKey: "enabled")
        journal.rebase(GodSyncDocument(revision: 2, records: [key: .object(legacy),
            "s:enabledAccounts": .object(["value": .object(["god:fixture": .bool(false)])])]), switches: true)
        XCTAssertEqual(journal.patch().operations.first?.value["enabled"], .bool(false))
        XCTAssertEqual(journal.patch().operations.first?.value["reading"]?["lastSuccessAt"], .number(200))
    }

    @MainActor
    func testStaleDeviceRefreshCannotUndoAnotherDevicesDisable() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let a = try SyncFixture(), b = try SyncFixture()
        defer { a.remove(); b.remove(); SyncURLProtocol.handler = nil }
        let first = a.workspace(), second = b.workspace()
        defer { first.stop(); second.stop() }
        await first.authentication.restore(); await second.authentication.restore()
        let account = try XCTUnwrap(first.store.accounts.first)
        first.store.accountRegistry.setAccountEnabled(account, enabled: false)
        await first.synchronize()
        XCTAssertEqual(backend.documents[SyncFixture.ownerID]?.records["a:god:claude-1"]?["enabled"], .bool(false))
        XCTAssertTrue(try XCTUnwrap(second.store.accounts.first).enabled)
        backend.advanceObservation()
        await second.store.refreshScheduler.refresh(); await second.synchronize(); await first.synchronize()
        XCTAssertFalse(try XCTUnwrap(first.store.accounts.first).enabled)
        XCTAssertFalse(try XCTUnwrap(second.store.accounts.first).enabled)
        XCTAssertEqual(backend.documents[SyncFixture.ownerID]?.records["a:god:claude-1"]?["enabled"], .bool(false))
        XCTAssertNil(first.syncMessage); XCTAssertNil(second.syncMessage)
    }

    @MainActor
    func testWorkspaceOptOutStripsQueuedAccountSwitchButRetainsReading() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace(); defer { workspace.stop() }
        await workspace.authentication.restore()
        backend.advanceObservation(); await workspace.store.refreshScheduler.refresh()
        workspace.store.accountRegistry.setAccountEnabled(try XCTUnwrap(workspace.store.accounts.first), enabled: false)
        workspace.store.menuBarPresenter.setShowsAgentPrefix(false)
        let file = workspace.store.directory.appendingPathComponent("sync-journal.json")
        let queued = try JSONDecoder().decode(GodSyncJournal.self, from: Data(contentsOf: file))
        XCTAssertEqual(queued.pending["a:god:claude-1"]?["enabled"], .bool(false))
        workspace.setSyncSwitches(false)
        let sanitized = try JSONDecoder().decode(GodSyncJournal.self, from: Data(contentsOf: file))
        XCTAssertTrue(sanitized.enabledEdits.isEmpty)
        XCTAssertEqual(sanitized.pending["a:god:claude-1"]?["enabled"], .bool(true))
        await workspace.synchronize()
        let remote = backend.documents[SyncFixture.ownerID]?.records["a:god:claude-1"]
        XCTAssertEqual(remote?["enabled"], .bool(true))
        XCTAssertEqual(remote?["reading"]?["lastSuccessAt"], sanitized.pending["a:god:claude-1"]?["reading"]?["lastSuccessAt"])
        XCTAssertFalse(try XCTUnwrap(workspace.store.accounts.first).enabled)
    }

    private func syncAccount(enabled: Bool, observed: Double) -> SyncJSON {
        .object(["kind": .string("account"), "accountID": .string("god:fixture"), "enabled": .bool(enabled),
                 "reading": .object(["lastSuccessAt": .number(observed)])])
    }

    @MainActor
    func testExpiredSessionRefreshIsSharedAndPersistedBeforeUse() async throws {
        let backend = SyncBackend(); backend.tokenDelay = 0.03
        SyncURLProtocol.handler = { backend.respond($0) }
        let f = try SyncFixture(expired: true); defer { f.remove(); SyncURLProtocol.handler = nil }
        let auth = f.auth()
        let restore = Task { await auth.restore() }
        await Task.yield()
        let request = Task { try? await auth.request(path: "/session") }
        await restore.value; _ = await request.value
        XCTAssertTrue(auth.hasSession)
        XCTAssertEqual(backend.refreshCount, 1)
        let saved = try JSONDecoder().decode(GodToken.self, from: XCTUnwrap(f.tokenBytes))
        XCTAssertTrue(saved.refreshToken.hasSuffix("rotated"))
        XCTAssertGreaterThan(saved.expiresAt, Date().addingTimeInterval(200))
    }

    @MainActor
    func testLogoutDuringRestoreCannotResurrectTheSession() async throws {
        let backend = SyncBackend(); let started = expectation(description: "refresh started")
        backend.tokenDelay = 0.05; backend.onRefresh = { started.fulfill() }
        SyncURLProtocol.handler = { backend.respond($0) }
        let f = try SyncFixture(expired: true); defer { f.remove(); SyncURLProtocol.handler = nil }
        let auth = f.auth(); let restore = Task { await auth.restore() }
        await fulfillment(of: [started], timeout: 3)
        auth.signOut(); await restore.value
        XCTAssertNil(auth.user); XCTAssertNil(auth.token); XCTAssertNil(f.tokenBytes)
    }

    @MainActor
    func testTwoIndependentClientsSyncByUserAndCanOptOutAndBackIn() async throws {
        let backend = SyncBackend()
        SyncURLProtocol.handler = { backend.respond($0) }
        let a = try SyncFixture(), b = try SyncFixture(), other = try SyncFixture(userID: SyncFixture.otherID, quotaAccess: false)
        defer { a.remove(); b.remove(); other.remove(); SyncURLProtocol.handler = nil }
        let first = a.workspace(), second = b.workspace(), isolated = other.workspace()
        defer { first.stop(); second.stop(); isolated.stop() }
        await first.authentication.restore(); await second.authentication.restore()
        XCTAssertTrue(first.authentication.hasSession)
        XCTAssertEqual(first.store.accounts.map(\.sourceAccountID), ["claude-1"])
        XCTAssertEqual(second.store.accounts.map(\.sourceAccountID), ["claude-1"])
        XCTAssertTrue(first.syncSwitches); XCTAssertTrue(second.syncSwitches)
        first.store.menuBarPresenter.setShowsAgentPrefix(false); await first.synchronize(); await second.synchronize()
        XCTAssertFalse(second.store.showsAgentPrefix)
        second.setSyncSwitches(false); second.store.menuBarPresenter.setShowsAgentPrefix(true); await second.synchronize()
        first.store.storeInsights.setExpiryAlertsEnabled(false); first.store.updateRefreshInterval(15)
        await first.synchronize(); await second.synchronize()
        XCTAssertTrue(second.store.showsAgentPrefix)
        XCTAssertTrue(second.store.expiryAlertsEnabled)
        XCTAssertEqual(second.store.refreshSeconds, 15, "non-switch preferences still sync")
        second.setSyncSwitches(true); await second.synchronize()
        XCTAssertFalse(second.store.showsAgentPrefix); XCTAssertFalse(second.store.expiryAlertsEnabled)
        await isolated.authentication.restore()
        XCTAssertTrue(isolated.authentication.hasSession)
        XCTAssertTrue(isolated.store.accounts.isEmpty)
        XCTAssertTrue(isolated.store.showsAgentPrefix)
        XCTAssertEqual(isolated.store.refreshSeconds, 10)
        XCTAssertNil(first.syncMessage); XCTAssertNil(second.syncMessage)
        let oldDirectory = first.store.directory
        first.authentication.signOut()
        XCTAssertEqual(first.store.directory, a.root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldDirectory.appendingPathComponent("sync-journal.json").path))
    }

    @MainActor
    func testWorkspaceKeepsStoreIdentityAcrossSignInOutAndRestoresLocalPreferences() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let workspace = fixture.workspace(); defer { workspace.stop() }
        let store = workspace.store
        store.setCalendarTimeZone("UTC")
        await workspace.authentication.restore()
        XCTAssertTrue(workspace.store === store)
        XCTAssertFalse(store.accounts.isEmpty)
        let profile = store.directory
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("god-quotas.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("synced-quotas.json").path))
        workspace.authentication.signOut()
        XCTAssertTrue(workspace.store === store)
        XCTAssertEqual(store.directory, fixture.root)
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertEqual(store.calendarTimeZoneID, "UTC")
        XCTAssertEqual(store.refreshScheduler.activeTimerCount, 0)
    }

    @MainActor
    func testConcurrentChangesAndArchivedDatesSurviveConflictAndRestart() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let a = try SyncFixture(), b = try SyncFixture(); defer { a.remove(); b.remove(); SyncURLProtocol.handler = nil }
        let first = a.workspace(), second = b.workspace(); defer { first.stop(); second.stop() }
        await first.authentication.restore(); await second.authentication.restore()
        first.store.setCalendarTimeZone("UTC"); second.store.storeInsights.setExpiryAlertsEnabled(false)
        await first.synchronize(); backend.injectConflict = true; await second.synchronize(); await first.synchronize()
        XCTAssertEqual(second.store.calendarTimeZoneID, "UTC")
        XCTAssertFalse(first.store.expiryAlertsEnabled)
        let account = try XCTUnwrap(first.store.accounts.first)
        let record: SyncJSON = .object(["kind": .string("history"), "accountID": .string("god:claude-1"),
            "epoch": .string(SyncFixture.historyEpoch), "events": .array([.object(["id": .string("historic"), "label": .string("每周"), "group": .string("default"), "resetsAt": .number(Date().addingTimeInterval(-86400).timeIntervalSince1970)])])])
        try first.store.storeCloudSync.applyCloudRecords(["h:god:claude-1": record], switches: false)
        await first.synchronize(); await second.synchronize()
        XCTAssertTrue(second.store.calendarModel().events.contains { $0.id.windowID == "historic" })
        first.stop()
        let restored = a.workspace(); defer { restored.stop() }
        await restored.authentication.restore()
        XCTAssertEqual(restored.store.accounts.first?.id, account.id)
        XCTAssertTrue(restored.store.calendarModel().events.contains { $0.id.windowID == "historic" })
        XCTAssertNil(restored.syncMessage)
    }

    @MainActor
    func testMigrationPreservesExistingSelectionAndDoesNotUploadPathsOrCredentials() async throws {
        let backend = SyncBackend(); SyncURLProtocol.handler = { backend.respond($0) }
        let f = try SyncFixture(); defer { f.remove(); SyncURLProtocol.handler = nil }
        let source = f.root.appendingPathComponent("private-local-source.json")
        try JSONSerialization.data(withJSONObject: backend.quotas()).write(to: source)
        let cloud = f.workspace(); defer { cloud.stop() }
        var local = AccountConfig(provider: .snapshot, name: "Private local name", method: .snapshotFile, location: source.path, sourceAccountID: "claude-1", serviceLabel: "Claude Code")
        try await cloud.store.accountRegistry.connect(local)
        if let metric = cloud.store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == local.id && $0.windowID == "weekly" }) { cloud.store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        await cloud.authentication.restore()
        XCTAssertEqual(cloud.store.accounts.count, 1)
        local = try XCTUnwrap(cloud.store.accounts.first)
        XCTAssertTrue(cloud.store.menuBarPresenter.effectiveMenuSelection.contains(MenuQuotaMetric.selectionID(accountID: local.id, windowID: "weekly")))
        let records = try cloud.store.storeCloudSync.exportCloudRecords(), bytes = try JSONEncoder().encode(records)
        XCTAssertNil(records["h:god:claude-1"], "future schedules must not be unioned into historical events")
        let text = String(decoding: bytes, as: UTF8.self)
        for forbidden in [f.root.path, "private-local-source", "Private local name", "accessToken", "refreshToken", "sshHost", "\"location\""] { XCTAssertFalse(text.contains(forbidden), forbidden) }
        if let path = ProcessInfo.processInfo.environment["TOKENBAR_EXPORT_SYNC_FIXTURE"] { try bytes.write(to: URL(fileURLWithPath: path), options: .atomic) }
        XCTAssertNil(cloud.syncMessage)
    }

    func testIdentityProvenanceMakesHistoryEpochDistinctFromAmbiguousLegacyDigest() throws {
        let verified = AccountIdentity.verifiedKey(provider: "codex", accountID: "synthetic-account")
        let digest = ProviderClient.identity(provider: "codex", accountID: "synthetic-account")
        var reading = AccountReading(status: .connected, checkedAt: Date(), lastSuccessAt: nil)
        reading.identityKey = digest
        let legacyEpoch = GodSyncProjection.epoch(reading)
        reading.identityKey = verified
        XCTAssertNotNil(legacyEpoch)
        XCTAssertNotEqual(GodSyncProjection.epoch(reading), legacyEpoch)
        let verifiedEpoch = GodSyncProjection.epoch(reading)
        XCTAssertNotNil(verifiedEpoch)
        XCTAssertEqual(GodSyncProjection.epoch(reading), verifiedEpoch)
        reading.identityKey = AccountIdentity.locationKey(provider: "claude", location: "/synthetic/auth.json")
        XCTAssertNotNil(GodSyncProjection.epoch(reading))
        XCTAssertFalse(GodSyncProjection.epoch(reading)?.contains("synthetic") ?? true)
    }

    @MainActor
    func testMenuPanelKeepsPendingGodConfirmationCodeWhenFocusLeaves() async throws {
        let flow = DeviceAuthorizationFlow()
        SyncURLProtocol.handler = { flow.respond($0) }
        let fixture = try SyncFixture()
        defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let auth = fixture.auth()
        let opened = OpenedVerificationPages()
        auth.openVerificationPage = { url, _ in opened.urls.append(url) }
        let page = URL(string: GodIssuerPolicy.canonical + "/consent/openid/device-authorization?user_code=TEST-CODE")!

        XCTAssertTrue(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        XCTAssertFalse(auth.isSigningIn)
        XCTAssertNil(auth.userCode)
        XCTAssertNil(auth.verificationURL)
        XCTAssertNil(auth.user)

        flow.setPhase(.pending)
        auth.signIn()
        await waitUntil("synthetic grant exposes the confirmation code") { auth.userCode == "TEST-CODE" }
        XCTAssertFalse(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        XCTAssertTrue(auth.isSigningIn)
        XCTAssertEqual(auth.userCode, "TEST-CODE")
        XCTAssertEqual(auth.verificationURL, page)
        XCTAssertEqual(opened.urls.last, page)
        auth.openVerification()
        XCTAssertEqual(opened.urls.last, auth.verificationURL)
        auth.cancelSignIn()
        XCTAssertFalse(auth.isSigningIn)
        XCTAssertNil(auth.userCode)
        XCTAssertNil(auth.verificationURL)
        XCTAssertTrue(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        await Task.yield()
        XCTAssertNil(auth.userCode, "a cancelled attempt must not publish the code again")
        XCTAssertFalse(auth.isSigningIn)

        flow.setPhase(.expired)
        auth.signIn()
        await waitUntil("code is visible before expiry") { auth.userCode == "TEST-CODE" }
        XCTAssertFalse(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        XCTAssertEqual(auth.verificationURL, page)
        await waitUntil("expiry clears the pending sign-in", timeout: 12) { auth.isSigningIn == false && auth.userCode == nil }
        XCTAssertNil(auth.verificationURL)
        XCTAssertNil(auth.user)
        XCTAssertEqual(auth.message, GodError.expired.localizedDescription)
        XCTAssertTrue(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)

        auth.message = nil
        flow.setPhase(.finished)
        auth.signIn()
        await waitUntil("code is visible before the grant finishes") { auth.userCode == "TEST-CODE" }
        XCTAssertFalse(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        XCTAssertEqual(auth.verificationURL, page)
        await waitUntil("a finished grant clears the confirmation code", timeout: 12) { auth.isSigningIn == false && auth.userCode == nil && auth.user != nil }
        XCTAssertNil(auth.verificationURL)
        XCTAssertEqual(auth.user?.id, SyncFixture.ownerID)
        XCTAssertNil(auth.message)
        XCTAssertTrue(PopoverPolicy(signingInWithCode: auth.isSigningIn && !(auth.userCode ?? "").isEmpty, fileExporterPresented: false).dismissesOnFocusLoss)
        XCTAssertEqual(flow.deviceGrants, 3)
        XCTAssertFalse(opened.urls.isEmpty)
        XCTAssertTrue(opened.urls.allSatisfy { $0.host == "auth.robby.wang" })
        XCTAssertTrue(flow.hosts.allSatisfy { ["workbench.example.test", "auth.robby.wang", "auth.god.robby.wang"].contains($0) })
    }

    @MainActor
    private func waitUntil(_ label: String, timeout: TimeInterval = 12, _ ready: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !ready() {
            if Date() >= deadline {
                XCTFail(label)
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor
    func testRejectedQuotaAccessQuarantinesGodHistoryAndMenuWithoutSigningOutOrTouchingLocalSources() async throws {
        for status in [401, 403] {
            let fixture = try SyncFixture(), backend = SyncBackend()
            SyncURLProtocol.handler = { backend.respond($0) }
            defer { SyncURLProtocol.handler = nil; fixture.remove() }
            backend.includesTrends = true
            let workspace = fixture.workspace()
            await workspace.authentication.restore()
            let god = try XCTUnwrap(workspace.store.accounts.first(where: { $0.sourceAccountID == "claude-1" }))
            XCTAssertEqual(workspace.store.readings[god.id]?.windows.first?.remainingPercent, 70)
            XCTAssertNotNil(workspace.store.readings[god.id]?.windows.first?.usageTrend)
            if let metric = workspace.store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == god.id && $0.windowID == "weekly" }) { workspace.store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
            XCTAssertTrue(workspace.store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("70"))
            let localFile = fixture.root.appendingPathComponent("independent.json")
            let localData: [String: Any] = ["id": "independent", "status": "connected", "lastSuccessAt": Date().timeIntervalSince1970,
                "windows": [["id": "weekly", "label": "Independent", "remainingPercent": 55]]]
            try JSONSerialization.data(withJSONObject: localData).write(to: localFile)
            let local = AccountConfig(provider: .snapshot, name: "Independent", method: .snapshotFile, location: localFile.path)
            workspace.store.accounts.append(local)
            await workspace.store.refreshScheduler.refresh()
            let localReading = try XCTUnwrap(workspace.store.readings[local.id])
            backend.quotaStatus = status; backend.tokenStatus = 500
            await workspace.store.refreshScheduler.refresh(historyOnly: true)
            XCTAssertTrue(workspace.authentication.hasSession); XCTAssertNotNil(workspace.authentication.user)
            XCTAssertEqual(workspace.store.readings[god.id]?.status, .needsAuth)
            XCTAssertTrue(workspace.store.readings[god.id]?.windows.isEmpty == true)
            XCTAssertFalse(workspace.store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("70"))
            XCTAssertEqual(workspace.store.readings[local.id], localReading)
            // Even a stale file left behind by a failed replacement cannot
            // bypass the persisted source barrier after AppStore restarts.
            let godFile = workspace.store.directory.appendingPathComponent("god-quotas.json")
            try JSONSerialization.data(withJSONObject: backend.quotas()).write(to: godFile)
            let reloaded = AppStore(directory: workspace.store.directory, startTimers: false, defaults: workspace.store.preferences)
            await reloaded.refreshScheduler.refresh(historyOnly: true)
            XCTAssertEqual(reloaded.readings[god.id]?.status, .needsAuth)
            XCTAssertFalse(reloaded.menuBarPresenter.statusItemSnapshot().accessibilityTitle.contains("70"))
            backend.quotaStatus = 200; backend.tokenStatus = 200
            await workspace.store.refreshScheduler.refresh(historyOnly: true)
            XCTAssertEqual(workspace.store.readings[god.id]?.windows.first?.remainingPercent, 70)
            XCTAssertNotNil(workspace.store.readings[god.id]?.windows.first?.usageTrend)
            XCTAssertTrue(workspace.authentication.hasSession)
            workspace.stop(); reloaded.stop()
        }
    }

    func testEncodedSyncPatchOmitsCatalogOnlyAndLocalReadingFields() throws {
        let now = Date(timeIntervalSince1970: 1_793_145_600)
        var reading = AccountReading(
            status: .connected,
            checkedAt: now,
            lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 72, resetsAt: now.addingTimeInterval(3600))],
            credits: 100,
            unlimitedCredits: false,
            resetCardsAvailable: 1,
            resetCards: [ResetCard(status: "available", expiresAt: now.addingTimeInterval(7200), startsAt: now, grantedAt: now, resetType: "weekly")],
            name: "Private Name",
            email: "fixture@example.test",
            detail: "Private Detail",
            identityKey: String(repeating: "a", count: 64),
            planName: "Pro",
            planMultiplier: 10,
            sourceCollectedAt: now,
            sourceCollectedAtPresent: true,
            reason: "no_usage_data",
            retryAt: nil,
            resetHistory: [QuotaResetRecord(id: "weekly", label: "每周", group: "default", resetsAt: now.addingTimeInterval(-3600))],
            resetHistoryIdentity: SyncFixture.historyEpoch,
            product: "antigravity",
            displayOrder: .init(providerKey: "antigravity", providerWeight: 650, accountWeight: 100),
            category: "coding",
            unsubscribed: false,
            widgetPriority: .pinned,
            calendarEligible: true,
            renewal: TokenRenewalSummary(status: "active", autoRenew: true, nextDate: "2026-12-01"),
            usageMetrics: [UsageMetric(id: "requests", label: "请求", value: 12, unit: "requests",
                                       startsAt: now.addingTimeInterval(-3600), endsAt: now, observedAt: now)],
            reportedResetCards: ReportedResetCards(available: 1, detailsAt: now, provenance: .officialWeb, cards: [])
        )
        reading.codexUsageStage = .points
        reading.windows[0].usageTrend = QuotaUsageTrend(status: "ready", from: now.addingTimeInterval(-3600), to: now,
            bucketSeconds: 300, balancePoints: [QuotaBalancePoint(at: now, remaining: 72, connect: false)],
            totalUsed: 1, coverageSeconds: 60, observedAt: now)

        let account = AccountConfig(provider: .snapshot, name: "Antigravity 2", method: .snapshotFile,
                                    location: "/tmp/unused.json", sourceAccountID: "antigravity", serviceLabel: "Antigravity 2",
                                    displayOrder: .init(providerKey: "antigravity", providerWeight: 650, accountWeight: 100))
        let record = try GodSyncProjection.record(account: account, key: "god:antigravity", reading: reading)
        var dirtyObject = record.object!
        var dirtyReading = dirtyObject["reading"]!.object!
        dirtyReading["category"] = .string("coding")
        dirtyReading["unsubscribed"] = .bool(true)
        dirtyReading["widgetPriority"] = .string("pinned")
        dirtyReading["calendarEligible"] = .bool(true)
        dirtyReading["renewal"] = .object(["status": .string("active")])
        dirtyObject["reading"] = .object(dirtyReading)

        var journal = GodSyncJournal(remote: GodSyncDocument(revision: 4), baseline: [:],
                                     pending: ["a:god:antigravity": .object(dirtyObject)], initialized: true)
        let patchData = try JSONEncoder().encode(journal.patch())
        let patchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: patchData) as? [String: Any])
        let operations = try XCTUnwrap(patchJSON["operations"] as? [[String: Any]])
        let accountObject = try XCTUnwrap(operations.first?["value"] as? [String: Any])
        let readingObject = try XCTUnwrap(accountObject["reading"] as? [String: Any])

        for forbidden in ["category", "unsubscribed", "widgetPriority", "calendarEligible", "renewal",
                          "product", "displayOrder", "usageMetrics", "reportedResetCards", "name", "detail", "resetHistory"] {
            XCTAssertNil(readingObject[forbidden], "Forbidden sync reading key present: \(forbidden)")
        }
        XCTAssertNil(readingObject["reason"])
        let allowedReadingKeys: Set<String> = [
            "status", "checkedAt", "lastSuccessAt", "windows", "credits", "unlimitedCredits", "email",
            "planName", "planMultiplier", "identityKey", "resetHistoryIdentity", "sourceCollectedAt",
            "sourceCollectedAtPresent", "reason", "retryAt", "resetCardsAvailable", "resetCards"
        ]
        XCTAssertTrue(Set(readingObject.keys).isSubset(of: allowedReadingKeys))
        XCTAssertNoThrow(try GodSyncProjection.decodeReading(try XCTUnwrap(record["reading"])))

        journal.pending["a:god:antigravity"] = record
        let cleanData = try JSONEncoder().encode(journal.patch())
        let cleanPatch = try XCTUnwrap(JSONSerialization.jsonObject(with: cleanData) as? [String: Any])
        let cleanOps = try XCTUnwrap(cleanPatch["operations"] as? [[String: Any]])
        let cleanReading = try XCTUnwrap((cleanOps.first?["value"] as? [String: Any])?["reading"] as? [String: Any])
        for forbidden in ["category", "unsubscribed", "widgetPriority", "calendarEligible", "renewal"] {
            XCTAssertNil(cleanReading[forbidden])
        }
    }

    @MainActor
    func testSharedAccountKeepsIndependentWorkAndLifeMenusOnTwoMacs() async throws {
        let backend = SyncBackend()
        backend.documents[SyncFixture.ownerID] = GodSyncDocument(revision: 7, records: [
            "s:menuQuotaSelection": .object(["kind": .string("switch"), "name": .string("menuQuotaSelection"),
                "value": .array([.object(["accountID": .string("god:claude-1"), "windowID": .string("weekly")])])])
        ])
        SyncURLProtocol.handler = { backend.respond($0) }
        let fixture = try SyncFixture(); defer { fixture.remove(); SyncURLProtocol.handler = nil }
        let cloud = fixture.workspace(); defer { cloud.stop() }
        await cloud.authentication.restore()
        XCTAssertTrue(cloud.authentication.hasSession)
        XCTAssertNil(cloud.syncMessage)
        XCTAssertEqual(cloud.store.menuPresets.map(\.name), ["工作", "生活"])
        XCTAssertEqual(cloud.store.menuPresetsController.active?.name, "工作")
        XCTAssertFalse(cloud.store.menuPresetsController.isModified)
        let originalCloud = backend.documents[SyncFixture.ownerID]?.records["s:menuQuotaSelection"]
        XCTAssertNil(backend.documents[SyncFixture.ownerID]?.records["s:menuPresets"])
        XCTAssertNil(try cloud.store.storeCloudSync.exportCloudRecords()["s:menuQuotaSelection"])
        let replicaFixture = try SyncFixture(); defer { replicaFixture.remove() }
        let replica = replicaFixture.workspace(); defer { replica.stop() }
        await replica.authentication.restore()
        let second = replica.store.menuPresetsController.state
        XCTAssertNotEqual(second.activeID, cloud.store.activeMenuPresetID)
        let life = try XCTUnwrap(cloud.store.menuPresets.first { $0.name == "生活" })
        cloud.store.menuPresetsController.select(id: life.id)
        cloud.store.menuQuotaSelection = []
        cloud.store.menuBarPresenter.rememberMenuChoices()
        cloud.store.menuPresetsController.saveActive()
        cloud.store.menuPresetsController.rename(id: life.id, name: "仅此设备")
        cloud.store.menuBarPresenter.setShowsAgentPrefix(false)
        await cloud.synchronize()
        await replica.synchronize()
        XCTAssertFalse(replica.store.showsAgentPrefix)
        XCTAssertEqual(replica.store.menuPresetsController.state, second)
        XCTAssertEqual(replica.store.menuPresetsController.active?.name, "工作")
        replica.store.menuPresetsController.select(id: try XCTUnwrap(second.presets.last?.id))
        replica.setSyncSwitches(false)
        replica.setSyncSwitches(true)
        await replica.synchronize()
        await cloud.synchronize()
        XCTAssertEqual(cloud.store.menuPresetsController.active?.name, "仅此设备")
        XCTAssertEqual(cloud.store.activeMenuPresetID, life.id)
        XCTAssertEqual(cloud.store.menuQuotaSelection, [])
        XCTAssertNil(backend.documents[SyncFixture.ownerID]?.records["s:menuPresets"])
        XCTAssertEqual(backend.documents[SyncFixture.ownerID]?.records["s:menuQuotaSelection"], originalCloud)
        XCTAssertEqual(cloud.pendingRecordCount, 0)
        XCTAssertEqual(replica.pendingRecordCount, 0)
    }

    private func preference(_ name: String, _ value: SyncJSON) -> SyncJSON { .object(["kind": .string("preference"), "name": .string(name), "value": value]) }
}

private final class SyncFixture {
    static let origin = "https://workbench.example.test", ownerID = "11111111-1111-4111-8111-111111111111", otherID = "22222222-2222-4222-8222-222222222222"
    static let historyEpoch = "12345678-1234-1234-1234-123456789abc"
    static let configuration = GodConfiguration(schemaVersion: 1, issuer: GodIssuerPolicy.legacy, clientID: "tokenbar-macos", audience: origin + "/api/tokenbar/v1", apiURL: origin + "/api/tokenbar/v1", scopes: ["openid", "offline_access", "god.tokenbar.read", "god.tokenbar.sync"], authentication: "device_authorization", switchSyncDefault: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "GodSyncFixture." + UUID().uuidString
    let userID: String
    var tokenBytes: Data?
    init(userID: String = ownerID, quotaAccess: Bool = true, expired: Bool = false) throws {
        self.userID = userID
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(GodConnection(origin: Self.origin)).write(to: root.appendingPathComponent("god-connection.json"))
        let token = GodToken(accessToken: "synthetic-access-" + userID, refreshToken: "synthetic-refresh-" + userID, expiresAt: Date().addingTimeInterval(expired ? -1 : 300), configuration: Self.configuration,
                             user: GodUser(id: userID, label: "Fixture user", quotaAccess: quotaAccess))
        tokenBytes = try JSONEncoder().encode(token)
    }
    @MainActor func auth() -> GodAuthentication {
        let session = URLSessionConfiguration.ephemeral; session.protocolClasses = [SyncURLProtocol.self]
        let storage = GodSessionStorage(read: { _ in guard let data = self.tokenBytes else { throw GodError.signedOut }; return data },
                                       write: { data, _ in self.tokenBytes = data }, delete: { _ in self.tokenBytes = nil })
        return GodAuthentication(directory: root, http: GodHTTP(configuration: session), storage: storage)
    }
    @MainActor func workspace(startInDemo: Bool = false, journalLoader: @escaping @Sendable (URL) -> GodSyncJournalLoad = { GodSyncJournalLoader.load($0) }) -> GodWorkspace {
        let session = URLSessionConfiguration.ephemeral; session.protocolClasses = [SyncURLProtocol.self]
        let storage = GodSessionStorage(read: { _ in guard let data = self.tokenBytes else { throw GodError.signedOut }; return data },
                                       write: { data, _ in self.tokenBytes = data }, delete: { _ in self.tokenBytes = nil })
        return GodWorkspace(directory: root, defaults: UserDefaults(suiteName: suite)!, http: GodHTTP(configuration: session),
                            storage: storage, startTimers: startInDemo, startInDemo: startInDemo, journalLoader: journalLoader)
    }
    func profileDirectory() -> URL {
        let hash = GodAuthentication.digest(Self.configuration.apiURL + "\n" + userID)
        return root.appendingPathComponent("GodProfiles").appendingPathComponent(hash)
    }
    func remove() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        let hash = GodAuthentication.digest(Self.configuration.apiURL + "\n" + userID)
        let preferences = "wang.robby.tokenbar.god." + GodAuthentication.digest(root.appendingPathComponent("GodProfiles").appendingPathComponent(hash).path)
        UserDefaults(suiteName: preferences)?.removePersistentDomain(forName: preferences)
        try? FileManager.default.removeItem(at: root)
    }
}

private final class SyncBackend: @unchecked Sendable {
    let lock = NSLock()
    var documents: [String: GodSyncDocument] = [:]
    var injectConflict = false
    private(set) var syncReads = 0
    var rejectSyncData = false
    var ignorePatch = false
    var refreshCount = 0
    var tokenDelay: TimeInterval = 0
    var onRefresh: (() -> Void)?
    var quotaStatus = 200
    var tokenStatus = 200
    var includesTrends = false
    private(set) var observed = Date()
    func advanceObservation() { lock.lock(); observed = observed.addingTimeInterval(120); lock.unlock() }
    func quotas() -> [String: Any] {
        var window: [String: Any] = ["id": "weekly", "label": "每周", "remainingPercent": 70, "resetsAt": observed.addingTimeInterval(3600).timeIntervalSince1970]
        if includesTrends {
            let formatter = ISO8601DateFormatter(), stamp = formatter.string(from: observed)
            window["usageTrend"] = ["status": "ready", "metric": "quota", "unit": "percentage-points", "from": formatter.string(from: observed.addingTimeInterval(-3600)),
                "to": stamp, "bucketSeconds": 300, "balancePoints": [["at": stamp, "remaining": 70, "connect": false]], "totalUsed": 0, "coverageSeconds": 1, "observedAt": stamp]
        }
        return ["schemaVersion": 1, "collectedAt": observed.timeIntervalSince1970, "accounts": [["id": "claude-1", "serviceLabel": "Claude Code", "status": "connected",
          "profile": ["email": "fixture@example.test"], "lastSuccessAt": observed.timeIntervalSince1970, "resetHistoryIdentity": SyncFixture.historyEpoch,
          "windows": [window]]]]
    }
    func respond(_ request: URLRequest) -> (Int, Data) {
        lock.lock(); defer { lock.unlock() }
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let user = auth.hasSuffix(SyncFixture.otherID) ? SyncFixture.otherID : SyncFixture.ownerID
        func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
        switch request.url!.path {
        case "/.well-known/openid-configuration":
            let issuer = SyncFixture.configuration.issuer
            return (200, json(["issuer": issuer, "device_authorization_endpoint": issuer + "/api/oidc/device-authorization", "token_endpoint": issuer + "/api/oidc/token", "revocation_endpoint": issuer + "/api/oidc/revocation",
                               "grant_types_supported": ["authorization_code", "refresh_token", "urn:ietf:params:oauth:grant-type:device_code"], "token_endpoint_auth_methods_supported": ["none"]]))
        case "/api/oidc/token":
            refreshCount += 1; onRefresh?(); if tokenDelay > 0 { Thread.sleep(forTimeInterval: tokenDelay) }
            if tokenStatus != 200 { return (tokenStatus, json(["error": "temporarily_unavailable"])) }
            return (200, json(["access_token": "synthetic-access-" + SyncFixture.ownerID, "refresh_token": "synthetic-refresh-rotated", "token_type": "Bearer", "expires_in": 300, "scope": SyncFixture.configuration.scopes.joined(separator: " ")]))
        case "/api/oidc/revocation": return (200, Data("{}".utf8))
        case "/api/tokenbar/v1/session": return (200, json(["schemaVersion": 1, "user": ["id": user, "label": "Fixture user", "quotaAccess": user == SyncFixture.ownerID]]))
        case "/api/tokenbar/v1/quotas":
            if quotaStatus != 200 { return (quotaStatus, json(["error": "quota_authorization_failed"])) }
            return user == SyncFixture.ownerID ? (200, json(quotas())) : (403, json(["error": "quotas_not_configured"]))
        case "/api/tokenbar/v1/sync":
            var document = documents[user] ?? GodSyncDocument()
            if request.httpMethod == "GET" { syncReads += 1 }
            if request.httpMethod == "PATCH" {
                if ignorePatch { return (200, try! JSONEncoder().encode(document)) }
                if rejectSyncData { return (400, json(["error": "invalid_sync_data"])) }
                let patch = try! JSONDecoder().decode(GodSyncPatch.self, from: request.httpBody ?? Data(reading: request.httpBodyStream!))
                if injectConflict { injectConflict = false; document.revision += 1; documents[user] = document }
                if patch.baseRevision != document.revision {
                    let state = try! SyncJSON.encode(document)
                    return (409, try! JSONEncoder().encode(SyncJSON.object(["error": .string("conflict"), "state": state])))
                }
                for operation in patch.operations { document.records[operation.key] = operation.value }
                document.revision += 1; documents[user] = document
            }
            return (200, try! JSONEncoder().encode(document))
        default: return (404, json(["error": "not_found"]))
        }
    }
}
private extension Data {
    init(reading stream: InputStream) {
        self.init(); stream.open(); defer { stream.close() }; var bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable { let count = stream.read(&bytes, maxLength: bytes.count); if count <= 0 { break }; append(bytes, count: count) }
    }
}
private final class OpenedVerificationPages: @unchecked Sendable {
    var urls: [URL] = []
}

private final class DeviceAuthorizationFlow: @unchecked Sendable {
    enum Phase { case pending, expired, finished }
    private let lock = NSLock()
    private var phase = Phase.pending
    private var requestedHosts: [String] = []
    private var grants = 0
    func setPhase(_ phase: Phase) { lock.lock(); self.phase = phase; lock.unlock() }
    var deviceGrants: Int { lock.lock(); defer { lock.unlock() }; return grants }
    var hosts: [String] { lock.lock(); defer { lock.unlock() }; return requestedHosts }
    func respond(_ request: URLRequest) -> (Int, Data) {
        lock.lock(); defer { lock.unlock() }
        if let host = request.url?.host { requestedHosts.append(host) }
        func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
        var config = SyncFixture.configuration; config.issuer = GodIssuerPolicy.canonical
        let issuer = config.issuer
        switch request.url?.path {
        case "/api/tokenbar/v1/configuration":
            return (200, try! JSONEncoder().encode(config))
        case "/.well-known/openid-configuration":
            return (200, json(["issuer": issuer, "device_authorization_endpoint": issuer + "/api/oidc/device-authorization", "token_endpoint": issuer + "/api/oidc/token", "revocation_endpoint": issuer + "/api/oidc/revocation",
                               "grant_types_supported": ["urn:ietf:params:oauth:grant-type:device_code"], "token_endpoint_auth_methods_supported": ["none"]]))
        case "/api/oidc/device-authorization":
            grants += 1
            return (200, json(["device_code": "synthetic-device-secret", "user_code": "TEST-CODE",
                               "verification_uri": issuer + "/consent/openid/device-authorization",
                               "verification_uri_complete": issuer + "/consent/openid/device-authorization?user_code=TEST-CODE",
                               "expires_in": phase == .expired ? 1 : 600, "interval": 5]))
        case "/api/oidc/token":
            if phase == .finished {
                return (200, json(["access_token": "synthetic-access-token-value", "refresh_token": "synthetic-refresh-token-value", "token_type": "Bearer", "expires_in": 300, "scope": SyncFixture.configuration.scopes.joined(separator: " ")]))
            }
            return (400, json(["error": "authorization_pending"]))
        case "/api/tokenbar/v1/session":
            return (200, json(["schemaVersion": 1, "user": ["id": SyncFixture.ownerID, "label": "Fixture user", "quotaAccess": true]]))
        case "/api/oidc/revocation":
            return (200, Data("{}".utf8))
        default:
            return (404, json(["error": "not_found"]))
        }
    }
}

private final class SyncURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return }
        let (status, data) = handler(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
