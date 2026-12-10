import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class EmailIdentityTests: XCTestCase {
    func testEmailValidationReusesCompiledExpression() {
        let expression = AccountEmail.validationExpression
        for value in ["person@example.com", "invalid", "other+tag@example.test"] {
            _ = AccountEmail.validated(value)
            XCTAssertTrue(AccountEmail.validationExpression === expression,
                          "Validation must reuse the compiled rule across calls.")
        }
    }

    func testEmailValidationPreservesLengthCharacterAndAnchorBoundaries() {
        let longest = String(repeating: "a", count: 242) + "@example.com"
        XCTAssertEqual(longest.count, 254)
        for value in ["person@example.com", "a.b+tag_!#$%&'*-/=?^`{|}~@sub-domain.example.COM", longest,
                      "a@" + String(repeating: "b", count: 63) + ".co",
                      "a@example." + String(repeating: "c", count: 63)] {
            XCTAssertEqual(AccountEmail.validated(value), value)
        }
        XCTAssertEqual(AccountEmail.validated("  person@example.com  "), "person@example.com")
        XCTAssertNil(AccountEmail.validated(nil))
        for value in ["a" + longest, "person@example.c", "person@example." + String(repeating: "c", count: 64),
                      "person@-example.com", "person@example-.com", "a@@example.com",
                      "person@example.com suffix", "prefix person@example.com", "person@example.com\n",
                      "person@example.com\r", "person\t@example.com", "person\0@example.com",
                      "用户@example.com", "person@例子.com", "person@example.中国", "😀@example.com"] {
            XCTAssertNil(AccountEmail.validated(value), "Unexpectedly accepted: \(value.debugDescription)")
        }
    }

    @MainActor func testLegacyMenuObservationCannotOutliveAnExplicitIdentityEpoch() async throws {
        for status in ["needs_auth", "unavailable"] {
            let environment = try Fixture()
            defer { environment.clean() }
            try environment.write(email: "previous@example.test")
            let store = environment.store()
            defer { store.stop() }
            try await store.accountRegistry.connect(environment.account)
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "94%")

            try environment.write(email: nil, status: status, epoch: "22222222-2222-4222-8222-222222222222")
            await store.refreshScheduler.refresh()
            let widget = try XCTUnwrap(store.widgetSnapshot()).accounts[0]
            XCTAssertEqual(widget.status, status == "needs_auth" ? .needsAuth : .unavailable)
            XCTAssertNil(widget.email)
            XCTAssertTrue(widget.metrics.isEmpty)
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—",
                           "An unbound legacy balance cannot identify the new epoch.")
            let record = try XCTUnwrap(environment.persistedCache()[environment.account.id.uuidString])
            XCTAssertNil(record.menu)
            XCTAssertNil(record.email)
            let restored = environment.store()
            defer { restored.stop() }
            XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")

            // A later missing epoch and a restart must not revive the discarded observation.
            try environment.write(email: nil, status: "needs_auth")
            await store.refreshScheduler.refresh()
            XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
            let restarted = environment.store()
            defer { restarted.stop() }
            XCTAssertEqual(restarted.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
            XCTAssertTrue(try XCTUnwrap(restarted.widgetSnapshot()).accounts[0].metrics.isEmpty)
            XCTAssertNil(try environment.persistedCache()[environment.account.id.uuidString]?.menu)
        }
    }

    @MainActor func testLegacyMenuMigrationDiscardsUnboundHistoryAndPreservesOriginalFile() throws {
        let environment = try Fixture()
        defer { environment.clean() }
        try FileManager.default.createDirectory(at: environment.state, withIntermediateDirectories: true)
        try JSONEncoder().encode([environment.account]).write(to: environment.state.appendingPathComponent("accounts.json"))
        let now = Date()
        let previous = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 94)],
            email: "previous@example.test", identityKey: "same-slot")
        let current = AccountReading(status: .needsAuth, checkedAt: now, identityKey: "same-slot",
            resetHistoryIdentity: "22222222-2222-4222-8222-222222222222")
        let legacy = try JSONEncoder().encode([environment.account.id: MenuReadingCache(account: environment.account, reading: previous)])
        let legacyFile = environment.state.appendingPathComponent("menu-readings.json")
        try legacy.write(to: legacyFile)
        try JSONEncoder().encode([environment.account.id: current]).write(to: environment.state.appendingPathComponent("readings.json"))

        let store = environment.store()
        defer { store.stop() }
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
        XCTAssertNil(store.readingCache[environment.account.id]?.menu)
        XCTAssertNil(try environment.persistedCache()[environment.account.id.uuidString]?.menu)
        XCTAssertEqual(try Data(contentsOf: legacyFile), legacy, "Migration must preserve legacy files for downgrade safety.")
        let restarted = environment.store()
        defer { restarted.stop() }
        XCTAssertNil(restarted.readingCache[environment.account.id]?.menu)
        XCTAssertEqual(restarted.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    func testEmailValidationNeverAcceptsDisplayNamesOrControls() {
        XCTAssertEqual(AccountEmail.validated(" person@example.com "), "person@example.com")
        for value in ["Personal Name", "Person <person@example.com>", "person@example.com\n", "person\n@example.com", "not-an-email", "", "a@localhost"] {
            XCTAssertNil(AccountEmail.validated(value))
        }
    }

    @MainActor func testEmailRemainsIdentifiableDuringFailureWithoutMakingQuotaFresh() async throws {
        let environment = try Fixture()
        defer { environment.clean() }
        try environment.write(email: "person@example.com")
        let store = environment.store()
        try await store.accountRegistry.connect(environment.account)
        let id = environment.account.id
        XCTAssertEqual(store.accountRegistry.accountIdentityLabel(environment.account), "person@example.com")
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("Legacy Personal Name"))
        let permissions = try FileManager.default.attributesOfItem(atPath: environment.state.appendingPathComponent("reading-cache.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)

        try environment.write(email: nil, status: "needs_auth")
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings[id]?.status, .needsAuth)
        XCTAssertEqual(store.accountRegistry.accountIdentityLabel(environment.account), "person@example.com")
        XCTAssertTrue(store.accountRegistry.accountIdentityHelp(environment.account).contains("上次识别"))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~94%")
        XCTAssertTrue(store.menuBarPresenter.availableMenuMetrics.allSatisfy { $0.accountName == "person@example.com" })

        let restored = environment.store()
        XCTAssertEqual(restored.accountRegistry.accountIdentityLabel(environment.account), "person@example.com")
        XCTAssertEqual(restored.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~94%")
        restored.accountRegistry.remove(environment.account)
        XCTAssertNil(restored.accountRegistry.accountEmail(environment.account))
    }

    @MainActor func testIdentityChangeAndExplicitMissingEmailCannotReusePreviousIdentity() async throws {
        let environment = try Fixture()
        defer { environment.clean() }
        try environment.write(email: "first@example.com")
        let store = environment.store()
        try await store.accountRegistry.connect(environment.account)
        try environment.write(email: nil, status: "needs_auth", identity: "different-account")
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accountRegistry.accountIdentityLabel(environment.account), "邮箱待确认")
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("first@example.com"))

        try environment.write(email: "second@example.com", identity: "different-account")
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accountRegistry.accountIdentityLabel(environment.account), "second@example.com")
        try environment.write(email: nil, identity: "different-account")
        await store.refreshScheduler.refresh()
        XCTAssertNil(store.accountRegistry.accountEmail(environment.account))
        XCTAssertEqual(store.accountRegistry.accountIdentityLabel(environment.account), "邮箱待确认")
    }

    @MainActor func testSourceChangeDoesNotAttachSavedEmailToNewSource() async throws {
        let environment = try Fixture()
        defer { environment.clean() }
        try environment.write(email: "bound@example.com")
        let store = environment.store()
        try await store.accountRegistry.connect(environment.account)
        var replacement = environment.account
        replacement.location = environment.root.appendingPathComponent("different-source.json").path
        try JSONEncoder().encode([replacement]).write(to: environment.state.appendingPathComponent("accounts.json"))
        let restored = environment.store()
        XCTAssertEqual(restored.accountRegistry.accountIdentityLabel(replacement), "邮箱待确认")
        XCTAssertNil(restored.readings[replacement.id])
        XCTAssertTrue(restored.menuBarPresenter.availableMenuMetrics.allSatisfy { !$0.accountName.contains("bound@example.com") && !$0.accountName.contains("Legacy") })
        let restartedAgain = environment.store()
        XCTAssertEqual(restartedAgain.accountRegistry.accountIdentityLabel(replacement), "邮箱待确认")
        XCTAssertNil(restartedAgain.readings[replacement.id])
    }

    @MainActor func testNewEpochWithoutEmailCannotLabelNewHistoryWithPreviousAccount() async throws {
        for status in ["stale", "needs_auth", "unavailable"] {
            let environment = try Fixture()
            defer { environment.clean() }
            let firstEpoch = "11111111-1111-4111-8111-111111111111"
            let nextEpoch = "22222222-2222-4222-8222-222222222222"
            try environment.write(email: "previous@example.test", epoch: firstEpoch)
            let store = environment.store()
            defer { store.stop() }
            try await store.accountRegistry.connect(environment.account)
            let originalIdentity = store.readings[environment.account.id]?.identityKey
            try environment.write(email: nil, status: status, epoch: nextEpoch)
            await store.refreshScheduler.refresh()
            XCTAssertEqual(store.readings[environment.account.id]?.identityKey, originalIdentity,
                           "A source slot may retain its key while its account epoch changes.")
            XCTAssertNil(store.accountRegistry.accountEmail(environment.account))
            XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("previous@example.test"))
            if let reading = store.readings[environment.account.id], let window = reading.windows.first {
                let row = try XCTUnwrap(QuotaAnalysisRow(account: environment.account, reading: reading, window: window,
                    accountLabel: store.accountRegistry.accountIdentityLabel(environment.account), product: "codex"))
                XCTAssertFalse(QuotaRecapCSV.make(rows: [row], range: .hour, now: Date()).contains("previous@example.test"))
            }
            // Clearing the mismatched binding must survive a later response
            // without an epoch and a restart, rather than just hiding the label.
            try environment.write(email: nil, status: "needs_auth")
            await store.refreshScheduler.refresh()
            XCTAssertNil(store.accountRegistry.accountEmail(environment.account))
            let restarted = environment.store()
            defer { restarted.stop() }
            XCTAssertNil(restarted.accountRegistry.accountEmail(environment.account))
        }
    }

    @MainActor func testSameEpochKeepsRememberedEmailDuringAuthenticationFailure() async throws {
        let environment = try Fixture()
        defer { environment.clean() }
        let epoch = "11111111-1111-4111-8111-111111111111"
        try environment.write(email: "same@example.test", epoch: epoch)
        let store = environment.store()
        defer { store.stop() }
        try await store.accountRegistry.connect(environment.account)
        let observed = try XCTUnwrap(store.readings[environment.account.id]?.lastSuccessAt)
        try environment.write(email: nil, status: "needs_auth", epoch: epoch)
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.accountRegistry.accountEmail(environment.account), "same@example.test")
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~94%")
        XCTAssertEqual(try environment.persistedCache()[environment.account.id.uuidString]?.menu?.reading.lastSuccessAt, observed)
        let restarted = environment.store()
        defer { restarted.stop() }
        XCTAssertEqual(restarted.accountRegistry.accountEmail(environment.account), "same@example.test")
        XCTAssertEqual(restarted.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~94%")
        XCTAssertTrue(try XCTUnwrap(restarted.widgetSnapshot()).accounts[0].metrics.isEmpty)
        try environment.write(email: nil, status: "needs_auth")
        await restarted.refreshScheduler.refresh()
        let restartedAgain = environment.store()
        defer { restartedAgain.stop() }
        XCTAssertEqual(restartedAgain.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "~94%")
        XCTAssertEqual(try environment.persistedCache()[environment.account.id.uuidString]?.menu?.reading.resetHistoryIdentity, epoch)
    }

    @MainActor func testLegacyEmailCacheLoadsButCannotIdentifyAnUnboundEpoch() async throws {
        let environment = try Fixture()
        defer { environment.clean() }
        try FileManager.default.createDirectory(at: environment.state, withIntermediateDirectories: true)
        try JSONEncoder().encode([environment.account]).write(to: environment.state.appendingPathComponent("accounts.json"))
        let saved = RememberedAccountEmail(email: "legacy@example.test",
            sourceSignature: AccountEmail.sourceSignature(environment.account), identityKey: nil)
        let cache = environment.state.appendingPathComponent("account-emails.json")
        let original = try JSONEncoder().encode([environment.account.id: saved])
        XCTAssertFalse(String(decoding: original, as: UTF8.self).contains("resetHistoryIdentity"))
        try original.write(to: cache)
        let store = environment.store()
        defer { store.stop() }
        XCTAssertEqual(store.accountRegistry.accountEmail(environment.account), "legacy@example.test")
        let restarted = environment.store()
        defer { restarted.stop() }
        XCTAssertEqual(restarted.accountRegistry.accountEmail(environment.account), "legacy@example.test")
        try environment.write(email: nil, status: "stale", epoch: "22222222-2222-4222-8222-222222222222")
        await restarted.refreshScheduler.refresh()
        XCTAssertNil(restarted.accountRegistry.accountEmail(environment.account))
        XCTAssertEqual(try Data(contentsOf: cache), original, "Legacy files remain untouched for downgrade safety.")
        let file = PersistenceFile<[String: ReadingCache]>(name: "reading-cache.json", schemaVersion: 1)
        guard case let .loaded(records) = PersistenceStore(directory: environment.state).load(file) else {
            return XCTFail("Migrated cache must remain readable.")
        }
        XCTAssertNil(records[environment.account.id.uuidString]?.email)
        let reloaded = environment.store()
        XCTAssertNil(reloaded.accountRegistry.accountEmail(environment.account))
    }

    @MainActor func testNotificationsAndMenusUseEmailWithoutChangingSelectionIDs() async throws {
        let environment = try Fixture()
        defer { environment.clean() }
        try environment.write(email: "very.long.account.address.for.accessibility@example.com", alert: true)
        let store = environment.store()
        try await store.accountRegistry.connect(environment.account)
        var notices = store.noticePreferences; notices.quietStart = 0; notices.quietEnd = 0
        store.storeInsights.updateNoticePreferences(notices)
        let metric = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first)
        XCTAssertEqual(metric.id, MenuQuotaMetric.selectionID(accountID: environment.account.id, windowID: "weekly"))
        XCTAssertEqual(metric.accountName, "very.long.account.address.for.accessibility@example.com")
        XCTAssertEqual(store.storeInsights.nextNotice(at: nil, only: .useBeforeReset)?.expiry?.accountName, metric.accountName)
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("Codex"), "The tooltip keeps the full service name when the menu uses an icon or plain values.")
        XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("Legacy"))
    }

    @MainActor private final class Fixture {
        let root: URL
        let state: URL
        let snapshot: URL
        let defaults: UserDefaults
        let suite: String
        let account: AccountConfig
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            state = root.appendingPathComponent("state")
            snapshot = root.appendingPathComponent("quota.json")
            suite = "TokenBar.EmailIdentityTests." + UUID().uuidString
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(false, forKey: "showsAgentPrefix.v1")
            account = AccountConfig(provider: .snapshot, name: "Legacy Personal Name", method: .snapshotFile, location: snapshot.path, sourceAccountID: "example", serviceLabel: "Codex")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func store() -> AppStore { AppStore(directory: state, startTimers: false, defaults: defaults) }
        func persistedCache() throws -> [String: ReadingCache] {
            guard case let .loaded(records) = PersistenceStore(directory: state).load(ReadingCache.file) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return records
        }
        func clean() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        func write(email: String?, status: String = "connected", identity: String = "stable-account", alert: Bool = false, epoch: String? = nil) throws {
            let now = Date()
            let formatter = ISO8601DateFormatter()
            let profile: [String: Any] = ["name": "Another Hidden Personal Name", "email": email as Any? ?? NSNull()]
            let hasQuota = status == "connected" || status == "stale"
            var account: [String: Any] = [
                "id": "example", "status": status, "checkedAt": formatter.string(from: now),
                "lastSuccessAt": hasQuota ? formatter.string(from: now) : NSNull(),
                "identity": ["provider": "example", "accountID": identity], "profile": profile,
                "windows": hasQuota ? [["id": "weekly", "label": "每周", "remainingPercent": 94,
                    "startsAt": formatter.string(from: now.addingTimeInterval(-600_000)),
                    "resetsAt": formatter.string(from: now.addingTimeInterval(alert ? 4_800 : 172_800))]] : []
            ]
            if let epoch { account["resetHistoryIdentity"] = epoch }
            try JSONSerialization.data(withJSONObject: account).write(to: snapshot, options: .atomic)
        }
    }
}
