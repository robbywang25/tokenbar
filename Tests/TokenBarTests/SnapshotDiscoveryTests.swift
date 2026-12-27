import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class SnapshotDiscoveryTests: XCTestCase {
    @MainActor
    func testAlreadyDeliveredQuotaRecoversOnlyTheRowThatWasWaitingForLogin() async throws {
        let f = try Fixture(); defer { f.remove() }
        let start = Date().addingTimeInterval(-30)
        try f.write([row("agent", at: start)])
        let store = f.store(); defer { store.stop() }
        try await store.accountRegistry.connectSnapshotSource(f.connection)
        let account = try XCTUnwrap(store.accounts.first)
        let scheduler = store.refreshScheduler
        let key = scheduler.refreshSourceKey(account)
        var failed = row("agent", at: start)
        failed["status"] = "needs_auth"
        failed["lastSuccessAt"] = NSNull()
        failed["checkedAt"] = start.timeIntervalSince1970
        failed["sourceCollectedAt"] = start.timeIntervalSince1970
        failed["windows"] = []
        try f.write([failed])
        await scheduler.refresh()
        XCTAssertEqual(store.readings[account.id]?.status, .needsAuth)
        XCTAssertTrue(scheduler.backoff.entries[key]?.waitingForLogin == true)
        try f.write([row("agent", at: start.addingTimeInterval(-1))])
        await scheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[account.id]?.status, .needsAuth)
        var recovered = row("agent", at: Date().addingTimeInterval(-2))
        recovered["sourceCollectedAt"] = Date().addingTimeInterval(-2).timeIntervalSince1970
        try f.write([recovered])
        scheduler.backoff.record(key, status: .needsAuth, error: .rateLimited(retryAfter: 900), at: Date())
        await scheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[account.id]?.status, .needsAuth)
        scheduler.backoff.record(key, status: .needsAuth, at: Date())
        await scheduler.refresh(bypassBackoff: false)
        XCTAssertEqual(store.readings[account.id]?.status, .connected)
        XCTAssertEqual(store.readings[account.id]?.windows.first?.remainingPercent, 70)
        XCTAssertNil(scheduler.backoff.entries[key])
    }

    @MainActor
    func testSubscribedServiceLabelChangesWithoutReplacingAccountOrMenuChoices() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("gemini-web", service: "Gemini")])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        let original = try XCTUnwrap(store.accounts.first)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == original.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        let selection = store.menuQuotaSelection
        let history = store.calendarModel().events.count
        try f.write([row("gemini-web", service: "Gemini Web")])
        await store.refreshScheduler.refresh()
        let updated = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.name, original.name)
        XCTAssertEqual(updated.serviceLabel, "Gemini Web")
        XCTAssertEqual(updated.menuAgentPrefix, "Gemini Web")
        XCTAssertEqual(store.menuQuotaSelection, selection)
        XCTAssertEqual(store.calendarModel().events.count, history)
        let restored = f.store(); await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.accounts.first?.id, original.id)
        XCTAssertEqual(restored.accounts.first?.serviceLabel, "Gemini Web")
        XCTAssertEqual(restored.menuQuotaSelection, selection)
    }

    @MainActor
    func testMetadataOnlyCloudImportUpdatesOrderingWithoutReplacingIdentityOrReadings() async throws {
        let f = try Fixture(); defer { f.remove() }
        let now = Date()
        var original = row("custom-logical-id", service: "Custom channel", at: now)
        original["product"] = "gemini-web"
        try f.write([original])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        let account = try XCTUnwrap(store.accounts.first)
        let reading = store.readings[account.id]
        XCTAssertEqual(account.accountDisplayOrder.providerKey, "google")
        var changed = original
        changed["displayOrder"] = ["version": 1, "providerKey": "google", "providerWeight": 50, "accountWeight": 10]
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "accounts": [changed]])
        try store.storeCloudSync.importCloudCatalog(SnapshotCatalog.parse(data, source: SnapshotSource.locationKey(f.connection), at: Date()), sourceID: f.connection.id)
        let updated = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(updated.id, account.id)
        XCTAssertEqual(updated.sourceAccountID, "custom-logical-id")
        XCTAssertEqual(updated.accountDisplayOrder.providerWeight, 50)
        XCTAssertEqual(updated.accountDisplayOrder.accountWeight, 10)
        XCTAssertEqual(store.readings[account.id]?.windows, reading?.windows)
        XCTAssertEqual(store.readings[account.id]?.lastSuccessAt, reading?.lastSuccessAt)
        XCTAssertEqual(store.readings[account.id]?.status, reading?.status)
        XCTAssertEqual(f.store().accounts.first?.displayOrder, updated.displayOrder)
    }

    func testCatalogAcceptsFutureProvidersAndAdditionalAccountsPreservingUnitsAndAge() throws {
        let old = Date().addingTimeInterval(-600)
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": old.timeIntervalSince1970,
            "accounts": [row("claude-42", at: old)], "additionalAccounts": [row("future-agent", service: "Future Agent", at: old)]])
        let catalog = try SnapshotCatalog.parse(data, source: "fixture", at: Date())
        XCTAssertEqual(catalog.entries.map(\.id), ["claude-42", "future-agent"])
        XCTAssertEqual(catalog.entries.map(\.serviceLabel), ["Claude Code", "Future Agent"])
        XCTAssertTrue(catalog.entries.allSatisfy { $0.reading.status == .stale })
        XCTAssertEqual(catalog.entries[1].reading.windows.first?.unit, "requests")
        XCTAssertEqual(catalog.entries[1].reading.lastSuccessAt!.timeIntervalSince1970, old.timeIntervalSince1970, accuracy: 0.001)
    }

    func testCatalogRejectsInvalidEnvelopesAndAmbiguousIDs() throws {
        let good = row("one")
        let bad: [[String: Any]] = [
            ["accounts": [good, good]], ["accounts": [good], "additionalAccounts": [good]],
            ["accounts": [row("bad\nid")]], ["accounts": [row("")]],
            ["accounts": [good], "additionalAccounts": "wrong"], ["accounts": [1]],
            ["accounts": [good], "schemaVersion": true], ["accounts": [good], "schemaVersion": 2],
            ["accounts": (0...1000).map { row("account-\($0)") }]
        ]
        for value in bad {
            XCTAssertThrowsError(try SnapshotCatalog.parse(JSONSerialization.data(withJSONObject: value), source: "fixture", at: Date()))
        }
    }

    @MainActor
    func testLegacyMigrationDiscoversAdditionWithoutRestartAndPreservesMenuHistoryAndUUIDs() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("claude-1")])
        var legacy = f.connection
        legacy.sourceAccountID = "claude-1"; legacy.serviceLabel = "Claude Code"
        try JSONEncoder().encode([legacy]).write(to: f.state.appendingPathComponent("accounts.json"))
        let store = f.store()
        await store.refreshScheduler.refresh()
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == legacy.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        let selection = store.menuQuotaSelection
        var source = f.connection; source.id = UUID()
        try await store.accountRegistry.connectSnapshotSource(source)
        XCTAssertEqual(store.accounts.first?.id, legacy.id)
        XCTAssertEqual(store.accounts.first?.snapshotSourceID, source.id)
        let oldHistory = store.calendarModel().events.count
        try f.write([row("claude-2", email: "new@example.test"), row("claude-1")])
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["claude-1", "claude-2"])
        XCTAssertEqual(store.menuQuotaSelection, selection)
        XCTAssertGreaterThan(store.calendarModel().events.count, oldHistory)
        let newAccount = try XCTUnwrap(store.accounts.last)
        XCTAssertEqual(store.accountRegistry.accountEmail(newAccount), "new@example.test")
        XCTAssertEqual(store.readings[newAccount.id]?.status, .connected)
        XCTAssertEqual(store.widgetSnapshot()?.accounts.count, 2)
        let restored = f.store()
        await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.accounts.map(\.id), store.accounts.map(\.id))
        XCTAssertEqual(restored.menuQuotaSelection, selection)
    }

    @MainActor
    func testMalformedSiblingMissingAccountAndFailedDocumentNeverEraseAccountsOrInventZero() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("one"), row("two")])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        let ids = store.accounts.map(\.id)
        let historyCount = store.calendarModel().events.count
        var broken = row("two"); broken["windows"] = [["id": "weekly", "remainingPercent": 900]]
        try f.write([row("one"), broken, row("three")])
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertEqual(store.readings[ids[0]]?.status, .connected)
        XCTAssertEqual(store.readings[ids[1]]?.reason, "invalid_data")
        XCTAssertTrue(store.readings[ids[1]]!.windows.isEmpty)
        try f.write([row("one")]); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertEqual(store.readings[ids[1]]?.status, .unavailable)
        XCTAssertGreaterThanOrEqual(store.calendarModel().events.count, historyCount)
        try Data("bad-json".utf8).write(to: f.snapshot); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertEqual(store.readings[ids[0]]?.status, .unavailable)
        try f.write([row("one"), row("two")]); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings[ids[1]]?.status, .connected)
        XCTAssertEqual(store.accounts[1].id, ids[1])
    }

    @MainActor
    func testRemovalSurvivesRefreshRestartAndDisablingDiscoveryKeepsExistingReadings() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("one"), row("two")])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        store.accountRegistry.remove(store.accounts[1]); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["one"])
        let restored = f.store()
        try f.write([row("one"), row("two"), row("three")])
        restored.accountRegistry.setAccountDiscovery(f.connection.id, enabled: false)
        await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.accounts.map(\.sourceAccountID), ["one"])
        XCTAssertEqual(restored.readings[restored.accounts[0].id]?.status, .connected)
        restored.accountRegistry.setAccountDiscovery(f.connection.id, enabled: true)
        await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.accounts.map(\.sourceAccountID), ["one", "three"])
    }

    @MainActor
    func testEmptySlotsAppearWhenConfiguredAndEmptySubscriptionKeepsDiscovering() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([["id": "pending", "status": "not_configured"], ["id": "chat", "status": "unsupported"]])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertEqual(store.snapshotSources.count, 1)
        try f.write([row("pending")]); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["pending"])
    }

    @MainActor
    func testMoreThanThirtyAccountsAndIndependentSourcesWithSameSlotIDs() async throws {
        let f = try Fixture(), other = try Fixture(); defer { f.remove(); other.remove() }
        try f.write((0..<40).map { row("new-\($0)") })
        try other.write([row("new-0", email: "other@example.test")])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        try await store.accountRegistry.connectSnapshotSource(other.connection)
        XCTAssertEqual(store.accounts.count, 41)
        XCTAssertEqual(Set(store.accounts.map(\.id)).count, 41)
        XCTAssertEqual(store.readings[store.accounts.last!.id]?.email, "other@example.test")
    }

    @MainActor
    func testSingleAccountSnapshotAlsoReceivesWeightsAndRetainsThemOnTransportFailure() async throws {
        let f = try Fixture(); defer { f.remove() }
        var value = row("gemini-web", service: "Gemini")
        value["displayOrder"] = ["version": 1, "providerKey": "google", "providerWeight": 50, "accountWeight": 10]
        try f.write([value])
        var config = f.connection; config.sourceAccountID = "gemini-web"; config.serviceLabel = "Gemini"
        let store = f.store(); try await store.accountRegistry.connect(config); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.first?.displayOrder?.providerWeight, 50)
        try Data("invalid-json".utf8).write(to: f.snapshot); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.first?.displayOrder?.providerWeight, 50)
        XCTAssertEqual(f.store().accounts.first?.displayOrder?.providerWeight, 50)
    }

    @MainActor
    func testLegacySingleAccountConnectionDoesNotSilentlySubscribe() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("one"), row("two")])
        var config = f.connection; config.sourceAccountID = "one"
        let store = f.store(); try await store.accountRegistry.connect(config); await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["one"])
        XCTAssertTrue(store.snapshotSources.isEmpty)
    }

    @MainActor
    func testDisconnectStopsSourceAndRemovesOnlyItsAccountsAcrossRestart() async throws {
        let f = try Fixture(), other = try Fixture(); defer { f.remove(); other.remove() }
        try f.write([row("one")]); try other.write([row("two")])
        let store = f.store(); try await store.accountRegistry.connectSnapshotSource(f.connection)
        try await store.accountRegistry.connectSnapshotSource(other.connection)
        store.accountRegistry.disconnectSnapshotSource(f.connection.id)
        let restored = f.store(); await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.snapshotSources.map(\.id), [other.connection.id])
        XCTAssertEqual(restored.accounts.map(\.sourceAccountID), ["two"])
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testDisconnectBatchSavesAccountsOnceAndCleansOnlyItsAccounts() async throws {
        let f = try Fixture(), other = try Fixture(); defer { f.remove(); other.remove() }
        try f.write((0..<40).map { row("slot-\($0)") })
        try other.write([row("slot-0", email: "other@example.test")])
        let store = f.store(); defer { store.stop() }
        try await store.accountRegistry.connectSnapshotSource(f.connection)
        try await store.accountRegistry.connectSnapshotSource(other.connection)
        let retained = try XCTUnwrap(store.accounts.first { $0.snapshotSourceID == other.connection.id })
        let removed = store.accounts.filter { $0.snapshotSourceID == f.connection.id }
        XCTAssertEqual(removed.count, 40)
        for metric in store.menuBarPresenter.availableMenuMetrics {
            store.menuBarPresenter.setMenuMetric(metric, enabled: true)
        }
        let retainedReading = store.readingCache[retained.id]
        let retainedHistory = store.resetCalendarHistory.accounts[retained.id]
        XCTAssertNotNil(retainedReading)
        XCTAssertNotNil(retainedHistory)
        XCTAssertEqual(store.resetCalendarHistory.accounts.count, 41)
        let writes = store.persistence.writeCounts
        var publications = 0
        store.onWidgetSnapshotChange = { _ in publications += 1 }

        store.accountRegistry.disconnectSnapshotSource(f.connection.id)

        XCTAssertEqual(store.persistence.writeCounts["accounts.json", default: 0] - writes["accounts.json", default: 0], 1)
        XCTAssertEqual(store.persistence.writeCounts["reading-cache.json", default: 0] - writes["reading-cache.json", default: 0], 1)
        XCTAssertEqual(store.persistence.writeCounts[ResetCalendarHistory.fileName, default: 0] - writes[ResetCalendarHistory.fileName, default: 0], 1)
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(store.accounts, [retained])
        XCTAssertEqual(store.snapshotSources.map(\.id), [other.connection.id])
        XCTAssertEqual(Set(store.readingCache.keys), [retained.id])
        XCTAssertEqual(store.readingCache[retained.id], retainedReading)
        XCTAssertEqual(Set(store.resetCalendarHistory.accounts.keys), [retained.id])
        XCTAssertEqual(store.resetCalendarHistory.accounts[retained.id], retainedHistory)
        XCTAssertEqual(Set(store.rememberedMenuMetrics.map(\.accountID)), [retained.id])
        XCTAssertEqual(Set(store.menuBarPresenter.availableMenuMetrics.filter {
            store.menuBarPresenter.menuMetricSelected($0)
        }.map(\.accountID)), [retained.id])
        XCTAssertEqual(store.widgetSnapshot()?.accounts.map(\.id), [retained.id])
        let restored = f.store(); defer { restored.stop() }
        XCTAssertEqual(restored.accounts, [retained])
        XCTAssertEqual(Set(restored.readingCache.keys), [retained.id])
        XCTAssertEqual(Set(restored.resetCalendarHistory.accounts.keys), [retained.id])
        XCTAssertNil(store.errorMessage)
    }

    @MainActor
    func testDisconnectAccountSaveFailureKeepsAccountsAndCachesButStopsSource() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("one"), row("two")])
        let store = f.store(); defer { store.stop() }
        try await store.accountRegistry.connectSnapshotSource(f.connection)
        let accounts = store.accounts, cache = store.readingCache, history = store.resetCalendarHistory
        let writes = store.persistence.writeCounts["accounts.json", default: 0]
        // Quarantine only the account file, leaving source persistence writable.
        store.persistence.markUnreadable(name: "accounts.json")

        store.accountRegistry.disconnectSnapshotSource(f.connection.id)

        XCTAssertTrue(store.snapshotSources.isEmpty)
        XCTAssertEqual(store.accounts, accounts)
        XCTAssertEqual(store.readingCache, cache)
        XCTAssertEqual(store.resetCalendarHistory, history)
        XCTAssertEqual(store.persistence.writeCounts["accounts.json", default: 0], writes)
        XCTAssertTrue(store.issues.contains { $0.key == .accountsWriteFailed })
        XCTAssertFalse(store.issues.contains { $0.key == .snapshotSourcesWriteFailed })
        let restored = f.store(); defer { restored.stop() }
        XCTAssertTrue(restored.snapshotSources.isEmpty)
        XCTAssertEqual(restored.accounts, accounts)
        XCTAssertNil(restored.accountRegistry.remove(accounts[0]), "Allow manual cleanup after a fresh launch")
    }

    @MainActor
    func testOneHTTPSReadPerSourceUsesSourceCredentialForEveryChildAndSurvivesRestart() async throws {
        let f = try Fixture(); defer { f.remove(); DiscoveryURLProtocol.handler = nil }
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": Date().timeIntervalSince1970,
            "accounts": [row("one"), row("two")]])
        var source = f.connection; source.method = .snapshotURL; source.location = "https://fixture.example.test/quotas"
        let sourceID = source.id.uuidString
        let counter = RequestCounter()
        DiscoveryURLProtocol.handler = { request in
            counter.increment()
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-secret")
            return data
        }
        let session = URLSessionConfiguration.ephemeral; session.protocolClasses = [DiscoveryURLProtocol.self]
        let client = ProviderClient(sessionConfiguration: session, credentialReader: { _, id in
            XCTAssertEqual(id, sourceID)
            return Data("fixture-secret".utf8)
        }, credentialKeychain: OAuthFakeKeychain())
        let store = f.store(client)
        try await store.accountRegistry.connectSnapshotSource(source)
        let before = counter.count
        await store.refreshScheduler.refresh()
        XCTAssertEqual(counter.count, before + 1)
        XCTAssertEqual(store.accounts.count, 2)
        let restored = f.store(client); await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.accounts.map(\.id), store.accounts.map(\.id))
        let saved = try String(contentsOf: f.state.appendingPathComponent("snapshot-sources.json"))
        XCTAssertFalse(saved.contains("fixture-secret"))
    }

    @MainActor
    func testDemoNeverPersistsDiscoveredChangesAndCorruptSourceSettingsArePreserved() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write([row("one")]); let store = f.store()
        try await store.accountRegistry.connectSnapshotSource(f.connection)
        store.loadDemo(); await store.refreshScheduler.refresh(); store.exitDemo()
        XCTAssertEqual(store.accounts.map(\.sourceAccountID), ["one"])
        let file = f.state.appendingPathComponent("snapshot-sources.json")
        try Data("corrupted-settings".utf8).write(to: file)
        let restored = f.store(); await restored.refreshScheduler.refresh()
        XCTAssertEqual(restored.accounts.count, 1)
        XCTAssertEqual(restored.readings[restored.accounts[0].id]?.status, .unavailable)
        XCTAssertEqual(try String(contentsOf: file), "corrupted-settings")
        XCTAssertNotNil(restored.errorMessage)
    }

    func testCatalogIntegersRequireExactIntRepresentation() throws {
        let cases: [(String, Int?)] = [
            (String(Int.min), Int.min), (String(Int.max), Int.max),
            ("9223372036854775808", nil), ("-9223372036854775809", nil),
            ("18446744073709551615", nil), ("1e30", nil), ("-1e30", nil),
            ("1.5", nil), ("2.0", 2), ("42", 42), ("true", nil), ("\"42\"", nil)
        ]
        for (literal, expected) in cases {
            let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("[\(literal)]".utf8)) as? [Any])
            XCTAssertEqual(ServerTokenCatalog.integer(values[0]), expected, literal)
        }
        XCTAssertNil(ServerTokenCatalog.integer(NSNumber(value: Double.infinity)))
        XCTAssertNil(ServerTokenCatalog.integer(NSNumber(value: Double.nan)))
    }

    func testCatalogVersionRejectsUnrepresentableIntegers() throws {
        for literal in [String(Int.max), "1", "9223372036854775808", "-9223372036854775809",
                        "18446744073709551615", "1e30", "-1e30", String(Int.min), "1.5"] {
            let data = Data("""
                {"accounts": [], "catalog": {"schemaVersion": 1, "catalogVersion": \(literal), "entries": []}}
                """.utf8)
            let parsed = try SnapshotCatalog.parse(data, source: "fixture", at: Date())
            if let expected = Int(literal), expected >= 1 {
                XCTAssertEqual(parsed.serverCatalog?.catalogVersion, expected, literal)
            } else {
                XCTAssertNil(parsed.serverCatalog, literal)
            }
        }
    }

    func testOptionalAccountNumbersRejectOverflowAndKeepBaseLabel() throws {
        let now = Date()
        let account = try JSONSerialization.data(withJSONObject: row("custom-number", service: "Custom Agent", at: now))
        let accountJSON = try XCTUnwrap(String(data: account, encoding: .utf8))
        let cases: [(String, Int?)] = [
            (String(Int.max), Int.max), (String(Int.min), Int.min), ("42", 42), ("2.0", 2),
            ("9223372036854775808", nil), ("-9223372036854775809", nil),
            ("18446744073709551615", nil), ("1e30", nil), ("-1e30", nil), ("1.5", nil)
        ]
        for (literal, expected) in cases {
            // Exercise both optional-number paths through actual JSON decoding.
            for inCatalog in [false, true] {
                let numberedRow = String(accountJSON.dropLast()) + ",\"accountNumber\":\(literal)}"
                let entries = inCatalog ? """
                    [{"id":"custom-number","providerKey":"other","provider":"Custom Agent","product":"custom",
                    "label":"Custom Agent","serviceLabel":"Custom Agent","category":"coding",
                    "unsubscribed":false,"defaultVisible":true,"widgetPriority":"normal",
                    "widgetEligible":true,"calendarEligible":true,"accountNumber":\(literal)}]
                    """ : "[]"
                let data = Data("""
                    {"accounts":[\(inCatalog ? accountJSON : numberedRow)],
                    "catalog":{"schemaVersion":1,"catalogVersion":1,"entries":\(entries)}}
                    """.utf8)
                let parsed = try SnapshotCatalog.parse(data, source: "fixture", at: now)
                let label = expected.flatMap { $0 >= 1 ? "Custom Agent \($0)" : nil } ?? "Custom Agent"
                XCTAssertEqual(parsed.entries.first?.serviceLabel, label, "\(literal), catalog: \(inCatalog)")
                if inCatalog {
                    XCTAssertEqual(parsed.serverCatalog?.entries.first?.accountNumber, expected, literal)
                }
            }
        }
    }

    func testCatalogMetadataAndAdditiveAccountFieldsDecodeSafely() throws {
        let now = Date()
        var antigravityRow = row("antigravity", service: "Antigravity", at: now)
        antigravityRow["product"] = "antigravity"
        antigravityRow["category"] = "coding"
        antigravityRow["unsubscribed"] = false
        antigravityRow["widgetPriority"] = "pinned"
        antigravityRow["calendarEligible"] = true
        antigravityRow["renewal"] = ["status": "active", "autoRenew": true, "nextDate": "2026-12-01"]

        let payload: [String: Any] = [
            "schemaVersion": 1,
            "collectedAt": ISO8601DateFormatter().string(from: now),
            "accounts": [antigravityRow],
            "catalog": [
                "schemaVersion": 1,
                "catalogVersion": 1,
                "generatedAt": ISO8601DateFormatter().string(from: now),
                "entries": [[
                    "id": "antigravity",
                    "providerKey": "antigravity",
                    "provider": "Antigravity",
                    "product": "antigravity",
                    "label": "Antigravity",
                    "serviceLabel": "Antigravity",
                    "category": "coding",
                    "subscriptionState": "active",
                    "unsubscribed": false,
                    "defaultVisible": true,
                    "widgetPriority": "pinned",
                    "widgetEligible": true,
                    "calendarEligible": true,
                    "renewalEligible": true
                ]]
            ]
        ]
        let parsed = try SnapshotCatalog.parse(JSONSerialization.data(withJSONObject: payload), source: "god", at: now)
        XCTAssertEqual(parsed.serverCatalog?.catalogVersion, 1)
        XCTAssertEqual(parsed.serverCatalog?.entries.first?.id, "antigravity")
        let entry = try XCTUnwrap(parsed.entries.first)
        XCTAssertEqual(entry.reading.category, "coding")
        XCTAssertEqual(entry.reading.unsubscribed, false)
        XCTAssertEqual(entry.reading.widgetPriority, .pinned)
        XCTAssertEqual(entry.reading.calendarEligible, true)
        XCTAssertEqual(entry.reading.renewal, TokenRenewalSummary(status: "active", autoRenew: true, nextDate: "2026-12-01"))
    }

    @MainActor
    func testCatalogOrderDefaultVisibleNumberingAndShortLabelAlignment() async throws {
        let f = try Fixture(); defer { f.remove() }
        let now = Date()
        func catalogEntry(id: String, providerKey: String, provider: String, product: String, label: String,
                          serviceLabel: String, shortLabel: String? = nil, accountNumber: Int? = nil,
                          defaultVisible: Bool = true, providerWeight: Int, accountWeight: Int) -> [String: Any] {
            var entry: [String: Any] = [
                "id": id,
                "providerKey": providerKey,
                "provider": provider,
                "product": product,
                "label": label,
                "serviceLabel": serviceLabel,
                "category": product == "gemini-web" || product == "chatgpt-dots" ? "chat" : "coding",
                "unsubscribed": false,
                "defaultVisible": defaultVisible,
                "widgetPriority": id == "antigravity-2" ? "pinned" : (defaultVisible ? "normal" : "hidden"),
                "widgetEligible": defaultVisible,
                "calendarEligible": defaultVisible,
                "displayOrder": ["version": 1, "providerKey": providerKey, "providerWeight": providerWeight, "accountWeight": accountWeight]
            ]
            if let shortLabel { entry["shortLabel"] = shortLabel }
            if let accountNumber { entry["accountNumber"] = accountNumber }
            return entry
        }

        // Deliberately write accounts in scrambled order without per-row displayOrder.
        var hiddenDots = row("chatgpt-dots", service: "ChatGPT Dots", at: now); hiddenDots["product"] = "chatgpt-dots"
        var web2 = row("gemini-web-2", service: "Gemini Web", at: now); web2["product"] = "gemini-web"
        var agy2 = row("antigravity-2", service: "Antigravity", at: now); agy2["product"] = "antigravity"
        var web1 = row("gemini-web", service: "Gemini Web", at: now); web1["product"] = "gemini-web"
        var web3 = row("gemini-web-3", service: "Gemini Web", at: now); web3["product"] = "gemini-web"

        let payload: [String: Any] = [
            "schemaVersion": 1,
            "collectedAt": now.timeIntervalSince1970,
            "accounts": [web2, hiddenDots, agy2, web1, web3],
            "catalog": [
                "schemaVersion": 1,
                "catalogVersion": 1,
                "entries": [
                    catalogEntry(id: "chatgpt-dots", providerKey: "openai", provider: "OpenAI", product: "chatgpt-dots",
                                 label: "ChatGPT Dots", serviceLabel: "ChatGPT Dots", defaultVisible: false,
                                 providerWeight: 100, accountWeight: 300),
                    catalogEntry(id: "gemini-web", providerKey: "google", provider: "Google", product: "gemini-web",
                                 label: "Gemini 1", serviceLabel: "Gemini Web", accountNumber: 1,
                                 providerWeight: 600, accountWeight: 100),
                    catalogEntry(id: "gemini-web-3", providerKey: "google", provider: "Google", product: "gemini-web",
                                 label: "Gemini 2", serviceLabel: "Gemini Web", accountNumber: 2,
                                 providerWeight: 600, accountWeight: 150),
                    catalogEntry(id: "gemini-web-2", providerKey: "google", provider: "Google", product: "gemini-web",
                                 label: "Gemini 3", serviceLabel: "Gemini Web", accountNumber: 3,
                                 providerWeight: 600, accountWeight: 200),
                    catalogEntry(id: "antigravity-2", providerKey: "antigravity", provider: "Antigravity", product: "antigravity",
                                 label: "Antigravity 2", serviceLabel: "Antigravity", shortLabel: "Antigravity 2",
                                 accountNumber: 2, providerWeight: 650, accountWeight: 200)
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: f.snapshot, options: .atomic)

        let store = f.store()
        try await store.accountRegistry.connectSnapshotSource(f.connection)

        XCTAssertFalse(store.accounts.contains(where: { $0.sourceAccountID == "chatgpt-dots" }))
        XCTAssertEqual(store.orderedAccounts.map(\.sourceAccountID), ["gemini-web", "gemini-web-3", "gemini-web-2", "antigravity-2"])
        XCTAssertEqual(store.orderedAccounts.map(\.displayService), ["Gemini Web 1", "Gemini Web 2", "Gemini Web 3", "Antigravity 2"])
        XCTAssertEqual(store.orderedAccounts.map(\.menuAgentPrefix), ["Gemini Web 1", "Gemini Web 2", "Gemini Web 3", "Antigravity 2"])

        // When a row carries a user-customized displayOrder, it overrides the catalog fallback.
        web2["displayOrder"] = ["version": 1, "providerKey": "google", "providerWeight": 50, "accountWeight": 10]
        var customPayload = payload
        customPayload["accounts"] = [web2, hiddenDots, agy2, web1, web3]
        try JSONSerialization.data(withJSONObject: customPayload).write(to: f.snapshot, options: .atomic)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.orderedAccounts.first?.sourceAccountID, "gemini-web-2")
    }

    @MainActor
    func testLargeCatalogPreservesSourceOwnershipDisabledAccountsAndOrder() throws {
        let f = try Fixture(); defer { f.remove() }
        let store = f.store()
        let file = SnapshotSource(connection: f.connection, excludedAccountIDs: ["slot-400"])
        var sshConnection = f.connection
        sshConnection.id = UUID(); sshConnection.method = .snapshotSSH
        sshConnection.sshHost = "fixture-host"; sshConnection.location = "/fixture/quotas.json"
        let ssh = SnapshotSource(connection: sshConnection)
        store.snapshotSources = [file, ssh]
        func accounts(_ source: SnapshotSource) -> [AccountConfig] {
            (0..<400).map { i in
                var account = source.connection
                account.id = UUID(); account.sourceAccountID = "slot-\(i)"
                account.name = "Local \(i)"; account.serviceLabel = "Old"
                // Adopt both legacy file and SSH accounts without changing UUIDs.
                account.snapshotSourceID = i == 0 ? nil : source.id
                account.enabled = i != 399
                return account
            }
        }
        let sshAccounts = accounts(ssh), fileAccounts = accounts(file)
        // Same slot IDs in the other source come first in the array.
        let original = sshAccounts + fileAccounts
        var excluded = file.connection
        excluded.id = UUID(); excluded.snapshotSourceID = file.id; excluded.sourceAccountID = "slot-400"
        // Removal shifts every subsequent array index before lookup construction.
        store.accounts = [excluded] + original
        func catalog(_ count: Int, label: String, offset: Int) -> SnapshotCatalog {
            SnapshotCatalog(entries: (0..<count).map { i in
                SnapshotCatalog.Entry(id: "slot-\(i)", serviceLabel: label,
                    reading: AccountReading(status: .connected, checkedAt: Date()),
                    displayOrder: AccountDisplayOrder(providerKey: "other", providerWeight: 900,
                        accountWeight: offset + i))
            })
        }
        let catalogs = [file.id: catalog(601, label: "File", offset: 1000),
                        ssh.id: catalog(400, label: "SSH", offset: 0)]
        XCTAssertTrue(store.accountRegistry.reconcileSnapshotAccounts(catalogs))
        XCTAssertEqual(store.accounts.count, 1000)
        XCTAssertEqual(Set(store.accounts.map(\.id)).count, 1000)
        XCTAssertEqual(Array(store.accounts.prefix(800).map(\.id)), original.map(\.id))
        for i in 0..<400 {
            let a = store.accounts[i], b = store.accounts[400 + i]
            XCTAssertEqual(a.snapshotSourceID, ssh.id)
            XCTAssertEqual(b.snapshotSourceID, file.id)
            XCTAssertEqual(a.name, sshAccounts[i].name)
            XCTAssertEqual(b.name, fileAccounts[i].name)
            XCTAssertEqual(a.enabled, i != 399); XCTAssertEqual(b.enabled, i != 399)
            XCTAssertEqual(a.serviceLabel, i == 399 ? "Old" : "SSH")
            XCTAssertEqual(b.serviceLabel, i == 399 ? "Old" : "File")
            XCTAssertEqual(a.displayOrder?.accountWeight, i == 399 ? nil : i)
            XCTAssertEqual(b.displayOrder?.accountWeight, i == 399 ? nil : 1000 + i)
        }
        let added = Array(store.accounts.suffix(200))
        XCTAssertEqual(added.map(\.sourceAccountID), (401...600).map { "slot-\($0)" })
        XCTAssertTrue(added.allSatisfy { $0.snapshotSourceID == file.id && $0.enabled })
        let ordered = store.orderedAccounts.map(\.id)
        let persisted = store.accounts
        XCTAssertTrue(store.accountRegistry.reconcileSnapshotAccounts(catalogs))
        XCTAssertEqual(store.accounts, persisted)
        XCTAssertEqual(store.orderedAccounts.map(\.id), ordered)
        XCTAssertEqual(f.store().accounts, persisted)
    }

    @MainActor
    func testReconciliationKeepsFirstOwnedSlotAndIndexesAppendedAccounts() throws {
        let f = try Fixture(); defer { f.remove() }
        let store = f.store(), source = SnapshotSource(connection: f.connection)
        store.snapshotSources = [source]
        var first = f.connection
        first.id = UUID(); first.snapshotSourceID = source.id
        first.sourceAccountID = "existing"; first.enabled = false
        var second = first; second.id = UUID(); second.enabled = true
        store.accounts = [first, second]
        let reading = AccountReading(status: .connected, checkedAt: Date())
        let entries = ["existing", "new", "new"].map {
            SnapshotCatalog.Entry(id: $0, serviceLabel: "Updated", reading: reading)
        }
        XCTAssertTrue(store.accountRegistry.reconcileSnapshotAccounts([source.id: SnapshotCatalog(entries: entries)]))
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertEqual(Array(store.accounts.prefix(2)), [first, second])
        XCTAssertEqual(store.accounts.last?.sourceAccountID, "new")
    }

    @MainActor
    func testLargeCatalogLookupCostDoesNotMultiplyByAccountCount() throws {
        let f = try Fixture(); defer { f.remove() }
        let store = f.store(), source = SnapshotSource(connection: f.connection)
        store.snapshotSources = [source]
        store.accounts = (0..<1000).map { i in
            var account = f.connection
            account.id = UUID(); account.sourceAccountID = "slot-\(i)"
            account.snapshotSourceID = source.id; account.serviceLabel = "Fixture"
            return account
        }
        let reading = AccountReading(status: .connected, checkedAt: Date())
        let entries = store.accounts.map {
            SnapshotCatalog.Entry(id: $0.sourceAccountID, serviceLabel: "Fixture", reading: reading)
        }
        let single = [source.id: SnapshotCatalog(entries: [entries.last!])]
        let full = [source.id: SnapshotCatalog(entries: entries)]
        XCTAssertTrue(store.accountRegistry.reconcileSnapshotAccounts(full))
        // Warmed, unchanged reconciliations exclude persistence and parsing costs.
        // Compare medians on the same machine; allow ample noise, but not 1000 scans.
        func median(_ catalogs: [UUID: SnapshotCatalog], iterations: Int) -> Double {
            (0..<5).map { _ in
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<iterations { _ = store.accountRegistry.reconcileSnapshotAccounts(catalogs) }
                return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(iterations)
            }.sorted()[2]
        }
        let singleCost = median(single, iterations: 20)
        let fullCost = median(full, iterations: 3)
        XCTAssertLessThan(fullCost, singleCost * 30,
            "1000 entries vs one entry: \(fullCost / singleCost)x; account lookups must be indexed")
    }

    @MainActor
    func testRepeatedLargeCloudCatalogImportPreservesIdentityReadingsAndPersistence() throws {
        let f = try Fixture(); defer { f.remove() }
        let store = f.store(), source = SnapshotSource(connection: f.connection)
        store.snapshotSources = [source]
        let now = Date()
        let rows = (0..<400).map { row("slot-\($0)", service: "Fixture", email: "fixture-\($0)@example.test", at: now) }
        var catalog = try SnapshotCatalog.parse(object: ["schemaVersion": 1, "accounts": rows], source: "fixture", at: now)
        try store.storeCloudSync.importCloudCatalog(catalog, sourceID: source.id)
        XCTAssertEqual(store.accounts.count, 400)
        let originals = store.accounts
        store.accounts[1].enabled = false
        let disabledReading = store.readings[originals[1].id]
        let missingReading = store.readings[originals[2].id]
        catalog.entries[0].serviceLabel = "Updated"
        catalog.entries[0].displayOrder = .init(providerKey: "other", providerWeight: 900, accountWeight: 7)
        catalog.entries[0].reading.windows[0].remaining = 25
        catalog.entries[1].reading.windows[0].remaining = 1
        catalog.entries.remove(at: 2)
        // Exercise the non-idempotent path, including reading lookup after reconciliation.
        try store.storeCloudSync.importCloudCatalog(catalog, sourceID: source.id)
        XCTAssertEqual(store.accounts.map(\.id), originals.map(\.id))
        XCTAssertEqual(store.accounts.map(\.name), originals.map(\.name))
        XCTAssertEqual(store.accounts[0].serviceLabel, "Updated")
        XCTAssertEqual(store.accounts[0].displayOrder, catalog.entries[0].displayOrder)
        XCTAssertEqual(store.readings[originals[0].id], catalog.entries[0].reading)
        XCTAssertFalse(store.accounts[1].enabled)
        XCTAssertEqual(store.readings[originals[1].id], disabledReading)
        XCTAssertEqual(store.readings[originals[2].id], missingReading)
        let accounts = store.accounts, cache = store.readingCache, revision = store.revision
        let writes = store.persistence.writeCounts
        for _ in 0..<3 { try store.storeCloudSync.importCloudCatalog(catalog, sourceID: source.id) }
        XCTAssertEqual(store.accounts, accounts)
        XCTAssertEqual(store.readingCache, cache)
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(store.persistence.writeCounts, writes)
        let restored = f.store()
        XCTAssertEqual(restored.accounts, accounts)
        XCTAssertEqual(restored.readings, store.readings)
    }

    @MainActor
    func testRepeatedCloudImportLookupScalingPerformance() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENBAR_PERF"] == "1", "Opt-in performance regression")
        let f = try Fixture(); defer { f.remove() }
        let store = f.store(), source = SnapshotSource(connection: f.connection)
        store.snapshotSources = [source]
        store.accounts = (0..<1000).map { index in
            var account = source.connection
            account.id = UUID(); account.sourceAccountID = "slot-\(index)"
            account.snapshotSourceID = source.id; account.serviceLabel = "Fixture"
            return account
        }
        let reading = AccountReading(status: .connected, checkedAt: Date())
        store.readings = Dictionary(uniqueKeysWithValues: store.accounts.map { ($0.id, reading) })
        let entries = store.accounts.map {
            SnapshotCatalog.Entry(id: $0.sourceAccountID, serviceLabel: "Fixture", reading: reading)
        }
        // Demo mode skips disk persistence to measure only unchanged-import lookup work.
        // Both catalogs retain the same 1000 owned accounts, including missing rows.
        store.isDemo = true
        let single = SnapshotCatalog(entries: [entries.last!]), full = SnapshotCatalog(entries: entries)
        let revision = store.revision
        func median(_ catalog: SnapshotCatalog) throws -> Double {
            try store.storeCloudSync.importCloudCatalog(catalog, sourceID: source.id)
            return try (0..<5).map { _ in
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<5 { try store.storeCloudSync.importCloudCatalog(catalog, sourceID: source.id) }
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 5
            }.sorted()[2]
        }
        let singleCost = try median(single), fullCost = try median(full)
        print("PERF cloud_import_single=\(singleCost)ns cloud_import_1000=\(fullCost)ns ratio=\(fullCost / singleCost)")
        XCTAssertLessThan(fullCost, singleCost * 8, "Unchanged imports must index catalog IDs instead of scanning for every owned account")
        XCTAssertEqual(store.revision, revision)
        XCTAssertEqual(store.accounts.count, 1000)
    }

    private func row(_ id: String, service: String? = nil, email: String = "fixture@example.test", at now: Date = Date()) -> [String: Any] {
        var value: [String: Any] = ["id": id, "status": "connected", "profile": ["email": email],
            "lastSuccessAt": now.timeIntervalSince1970,
            "windows": [["id": "weekly", "label": "每周", "remainingPercent": 70, "remaining": 70, "limit": 100,
                         "unit": "requests", "startsAt": now.addingTimeInterval(-86400).timeIntervalSince1970,
                         "resetsAt": now.addingTimeInterval(518400).timeIntervalSince1970]]]
        if let service { value["serviceLabel"] = service }
        return value
    }
}

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "TokenBarDiscoveryTests." + UUID().uuidString
    var state: URL { root.appendingPathComponent("state") }
    var snapshot: URL { root.appendingPathComponent("snapshot.json") }
    let connectionID = UUID()
    var connection: AccountConfig {
        AccountConfig(id: connectionID, provider: .snapshot, name: "Fixture source", method: .snapshotFile, location: snapshot.path)
    }
    init() throws { try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true) }
    func write(_ rows: [[String: Any]]) throws {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": Date().timeIntervalSince1970, "accounts": rows]).write(to: snapshot, options: .atomic)
    }
    @MainActor func store(_ client: ProviderClient = ProviderClient()) -> AppStore {
        AppStore(directory: state, client: client, startTimers: false, defaults: UserDefaults(suiteName: suite)!)
    }
    func remove() { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
}

private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); defer { lock.unlock() }; value += 1 }
}

private final class DiscoveryURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> Data)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let data = Self.handler!(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
