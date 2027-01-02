import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class WidgetSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_791_676_800)

    @MainActor
    func testProjectedAPIMetricDeadlineAndObservationMatchSharedFreshness() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(), config = account("Fixture")
        let sample = now.addingTimeInterval(-90)
        store.accounts = [config]
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            credits: 10, sourceCollectedAt: now.addingTimeInterval(-30), usageMetrics: [
                UsageMetric(id: "requests", label: "请求", value: 42, unit: "requests",
                    startsAt: sample.addingTimeInterval(-3_600), endsAt: sample, observedAt: sample)
            ])
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        let row = snapshot.accounts[0]
        XCTAssertEqual(row.observedAt, now)
        XCTAssertEqual(row.valueObservedAt, sample)
        XCTAssertEqual(row.freshUntil, now.addingTimeInterval(30))
        XCTAssertEqual(row.freshnessLevel(at: now.addingTimeInterval(29)), .fresh)
        XCTAssertEqual(row.freshnessLevel(at: now.addingTimeInterval(30)), .stale)
        XCTAssertEqual(row.observationText(at: now.addingTimeInterval(30)),
            FreshnessLevel.stale.observationText(observedAt: sample, at: now.addingTimeInterval(30)))
    }

    func testOptionalObservationTimeKeepsLegacySnapshotDecodableAndBoundsValidated() throws {
        let legacy = validSnapshot()
        let decoded = try JSONDecoder().decode(TokenBarWidgetSnapshot.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(decoded.accounts[0].valueObservedAt)
        XCTAssertNoThrow(try decoded.validate())
        XCTAssertEqual(decoded.accounts[0].freshnessLevel(at: now), .fresh)
        var updated = decoded
        updated.accounts[0].valueObservedAt = now.addingTimeInterval(-30)
        updated.accounts[0].freshUntil = now.addingTimeInterval(90)
        let restored = try JSONDecoder().decode(TokenBarWidgetSnapshot.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(restored, updated)
        XCTAssertNoThrow(try restored.validate())
        updated.accounts[0].valueObservedAt = now.addingTimeInterval(1)
        XCTAssertThrowsError(try updated.validate())
        updated.accounts[0].valueObservedAt = now.addingTimeInterval(-60)
        XCTAssertThrowsError(try updated.validate(), "A host rewrite cannot extend the oldest observation's lifetime.")
    }

    func testLegacyMetricWithoutResetDateDecodesAndOptionalDateRoundTrips() throws {
        let old = validSnapshot()
        let encoded = try JSONEncoder().encode(old)
        XCTAssertFalse(String(data: encoded, encoding: .utf8)!.contains("resetsAt"))
        let decoded = try JSONDecoder().decode(TokenBarWidgetSnapshot.self, from: encoded)
        XCTAssertNil(decoded.accounts[0].metrics[0].resetsAt)
        XCTAssertNoThrow(try decoded.validate())
        var updated = old
        updated.accounts[0].metrics[0].resetsAt = now.addingTimeInterval(3600)
        let restored = try JSONDecoder().decode(TokenBarWidgetSnapshot.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(restored.accounts[0].metrics[0].resetsAt, now.addingTimeInterval(3600))
        XCTAssertNoThrow(try restored.validate())
    }

    @MainActor
    func testProjectionCarriesEachWindowResetWithoutStartOrBorrowingDateForCredits() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let config = account("Fixture")
        let shortReset = now.addingTimeInterval(3600), weeklyReset = now.addingTimeInterval(259_200)
        store.accounts = [config]
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "short", label: "5 小时", remainingPercent: 60, resetsAt: shortReset),
                      QuotaWindow(id: "weekly", label: "每周", remainingPercent: 40, resetsAt: weeklyReset),
                      QuotaWindow(id: "unknown", label: "其他", remainingPercent: 30)])
        var snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        XCTAssertEqual(snapshot.accounts[0].metrics.map(\.resetsAt), [shortReset, weeklyReset, nil])
        XCTAssertNil(snapshot.accounts[0].urgencyWindow, "Missing cycle start does not prevent displaying an explicit reset date.")
        store.readings[config.id]?.credits = 125.5
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        XCTAssertEqual(snapshot.accounts[0].metrics.map(\.id), ["window-0", "window-1", "credits"])
        XCTAssertEqual(snapshot.accounts[0].metrics.map(\.resetsAt), [shortReset, weeklyReset, nil])
    }

    @MainActor
    func testHistoricalResetDateIsPreservedButUnknownObservationCannotExposeOne() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let config = account("Fixture")
        let expiredReset = now.addingTimeInterval(-60)
        store.accounts = [config]
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now.addingTimeInterval(-600),
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 40, resetsAt: expiredReset)], credits: 10)
        var snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        XCTAssertEqual(snapshot.accounts[0].status, .stale)
        XCTAssertEqual(snapshot.accounts[0].metrics.first?.resetsAt, expiredReset)
        XCTAssertNil(snapshot.accounts[0].metrics.first(where: { $0.id == "credits" })?.resetsAt)
        XCTAssertFalse(snapshot.accounts[0].isFresh(at: now))
        store.readings[config.id]?.status = .needsAuth
        store.readings[config.id]?.lastSuccessAt = nil
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertTrue(snapshot.accounts[0].metrics.isEmpty)
        XCTAssertNil(snapshot.accounts[0].observedAt)
    }

    @MainActor
    func testInvalidOptionalResetDateIsRejectedOnReadAndDroppedDuringProjection() throws {
        var invalid = validSnapshot()
        invalid.accounts[0].metrics[0].resetsAt = .distantFuture
        XCTAssertThrowsError(try invalid.validate())
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let config = account("Fixture")
        store.accounts = [config]
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 40, resetsAt: .distantFuture)])
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertNil(snapshot.accounts[0].metrics[0].resetsAt)
        XCTAssertNoThrow(try snapshot.validate())
    }

    @MainActor
    func testProjectionIncludesOnlyDisplayFieldsAndNeverPrivateInputs() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let account = AccountConfig(provider: .snapshot, name: "PRIVATE_PERSON_NAME", method: .snapshotSSH,
                                    location: "/PRIVATE_PATH/snapshot.json", sourceAccountID: "PRIVATE_SOURCE_ID",
                                    sshHost: "PRIVATE_SSH_HOST", sshUseSudo: true, serviceLabel: "Codex")
        let store = fixture.store()
        store.accounts = [account]
        store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "PRIVATE_WINDOW_ID", label: "每周", remainingPercent: 42, resetsAt: now.addingTimeInterval(3600)),
                      QuotaWindow(id: "reserve", label: "PRIVATE_RESERVE_LABEL", remainingPercent: 99, group: "reserve")],
            credits: 125.5, name: "PRIVATE_PROFILE_NAME", email: "fixture@example.test", detail: "PRIVATE_DETAIL_Bearer_SECRET",
            identityKey: "PRIVATE_IDENTITY_HASH", planName: "ChatGPT Pro 500", planMultiplier: 25)
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        let data = try JSONEncoder().encode(snapshot)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for forbidden in ["PRIVATE_", "sshHost", "sourceAccountID", "location", "credentials", "identityKey", "detail", "paymentHistory", "monthlyPrice"] {
            XCTAssertFalse(text.contains(forbidden), forbidden)
        }
        let row = try XCTUnwrap(snapshot.accounts.first)
        XCTAssertEqual(row.email, "fixture@example.test")
        XCTAssertEqual(row.provider, "Codex")
        XCTAssertEqual(row.plan, "Pro 50x")
        XCTAssertEqual(store.readings[account.id]?.planMultiplier, 25)
        XCTAssertEqual(row.metrics.map(\.label), ["每周", "剩余点数"])
        XCTAssertEqual(row.metrics.map(\.value), ["42%", "125.5 点"])
        XCTAssertEqual(row.freshUntil, now.addingTimeInterval(120))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path),
                       "Projecting widget data must not seed presets or persist private readings")
    }

    @MainActor
    func testWidgetUsesPro200AllowanceWhenTheCodexSnapshotHasNoMultiplier() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let account = AccountConfig(provider: .snapshot, name: "Fixture", method: .snapshotFile,
                                    location: "/fixture/snapshot.json", sourceAccountID: "codex-2", serviceLabel: "Codex 2")
        store.accounts = [account]
        store.readings[account.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 75)], planName: "ChatGPT Pro 200")
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        let row = try XCTUnwrap(snapshot.accounts.first)
        XCTAssertEqual(row.plan, "Pro 20x")
        XCTAssertNil(store.readings[account.id]?.planMultiplier)
    }

    @MainActor
    func testProjectionPrioritizesSelectedAccountsAndMetricsWhileExcludingDisabledAndReserve() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let first = account("First"), second = account("Second"), third = account("Third")
        var disabled = account("Disabled"); disabled.enabled = false
        store.accounts = [first, second, third, disabled]
        for config in store.accounts {
            store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [
                QuotaWindow(id: "one", label: "第一额度", remainingPercent: 10),
                QuotaWindow(id: "two", label: "第二额度", remainingPercent: 20),
                QuotaWindow(id: "three", label: "第三额度", remainingPercent: 30),
                QuotaWindow(id: "reserve", label: "Reserve", remainingPercent: 100, group: "reserve")
            ], credits: 80)
        }
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == first.id && $0.windowID == "one" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: false) }
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == third.id && $0.windowID == "three" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        let credits = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.first(where: { $0.accountID == third.id && $0.kind == .credits }))
        store.menuBarPresenter.setMenuMetric(credits, enabled: true)
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertEqual(snapshot.accounts.map(\.id), [third.id, first.id, second.id])
        XCTAssertEqual(snapshot.accounts[0].metrics.map(\.label), ["第三额度", "剩余点数", "第一额度"])
        XCTAssertEqual(snapshot.accounts[0].metrics.count, 3)
        XCTAssertTrue(snapshot.accounts.flatMap(\.metrics).allSatisfy { !$0.label.contains("Reserve") })
        store.loadDemo()
        XCTAssertNil(store.widgetSnapshot(at: now))
    }

    @MainActor
    func testProjectionFiltersHiddenAndUnsubscribedNonPinnedAndSortsPriorityBeforeTopEightCap() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()

        func makeAccount(_ sourceID: String, _ service: String, weight: Int) -> AccountConfig {
            let key = AccountDisplayOrder.providerKey(provider: service, sourceID: sourceID)
            return AccountConfig(provider: .snapshot, name: service, method: .snapshotFile, location: "/fixture/unused.json",
                                 sourceAccountID: sourceID, serviceLabel: service,
                                 displayOrder: AccountDisplayOrder(providerKey: key, providerWeight: weight, accountWeight: 100))
        }

        let hidden = makeAccount("gemini-api", "Gemini API", weight: 50)
        let freeCursor = makeAccount("cursor", "Cursor", weight: 100)
        let claudePinnedUnsub = makeAccount("claude-2", "Claude Code", weight: 200)
        let agyPinned = makeAccount("antigravity-2", "Antigravity 2", weight: 650)
        let lowTodayCN = makeAccount("today-cn", "TodayAI 中国版", weight: 150)
        let normals = (1...7).map { idx in
            makeAccount("codex-\(idx)", "Codex", weight: 300 + idx)
        }

        store.accounts = [hidden, freeCursor, lowTodayCN] + normals + [claudePinnedUnsub, agyPinned]
        func makeReading(priority: TokenWidgetPriority, unsubscribed: Bool) -> AccountReading {
            AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                           windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 55)],
                           unsubscribed: unsubscribed, widgetPriority: priority)
        }
        store.readings[hidden.id] = makeReading(priority: .hidden, unsubscribed: false)
        store.readings[freeCursor.id] = makeReading(priority: .normal, unsubscribed: true)
        store.readings[claudePinnedUnsub.id] = makeReading(priority: .pinned, unsubscribed: true)
        store.readings[agyPinned.id] = makeReading(priority: .pinned, unsubscribed: false)
        store.readings[lowTodayCN.id] = makeReading(priority: .low, unsubscribed: false)
        for item in normals {
            store.readings[item.id] = makeReading(priority: .normal, unsubscribed: false)
        }

        // Select hidden and low accounts in menu to verify priority tier still wins over selection.
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == hidden.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == lowTodayCN.id && $0.windowID == "weekly" }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }

        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        XCTAssertEqual(snapshot.accounts.count, TokenBarWidgetConstants.maximumDisplayedAccounts)
        XCTAssertEqual(snapshot.accounts.count, 8)
        XCTAssertFalse(snapshot.accounts.contains(where: { $0.id == hidden.id }))
        XCTAssertFalse(snapshot.accounts.contains(where: { $0.id == freeCursor.id }))
        XCTAssertFalse(snapshot.accounts.contains(where: { $0.id == lowTodayCN.id }), "Low priority must be displaced by 8 pinned+normal accounts")
        XCTAssertEqual(Array(snapshot.accounts.prefix(2)).map(\.id), [claudePinnedUnsub.id, agyPinned.id])
        XCTAssertEqual(snapshot.displayOrderedAccounts().map(\.id), snapshot.accounts.map(\.id))

        // Removing two normal accounts lets the low-priority account enter within the 8-account cap after pinned & normal.
        store.accounts.removeAll { $0.id == normals[5].id || $0.id == normals[6].id }
        let reduced = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertEqual(reduced.accounts.count, 8)
        XCTAssertEqual(Array(reduced.accounts.prefix(2)).map(\.id), [claudePinnedUnsub.id, agyPinned.id])
        XCTAssertEqual(reduced.accounts.last?.id, lowTodayCN.id)
        XCTAssertEqual(reduced.displayOrderedAccounts().last?.id, lowTodayCN.id)

        // Direct TokenBarWidgetSnapshot helpers must also filter hidden/non-pinned unsubscribed and sort pinned -> normal -> low.
        let syntheticHidden = TokenBarWidgetAccount(id: UUID(), email: nil, provider: "Gemini API", plan: nil,
            status: .connected, observedAt: now, freshUntil: now.addingTimeInterval(120), metrics: [],
            urgencyWindow: QuotaUrgencyWindow(label: "每周", remainingPercent: 1, startsAt: now.addingTimeInterval(-3600), resetsAt: now.addingTimeInterval(3600)),
            widgetPriority: .hidden, unsubscribed: false)
        let syntheticUnsub = TokenBarWidgetAccount(id: UUID(), email: nil, provider: "Cursor", plan: nil,
            status: .connected, observedAt: now, freshUntil: now.addingTimeInterval(120), metrics: [],
            widgetPriority: .normal, unsubscribed: true)
        let rawSnapshot = TokenBarWidgetSnapshot(generatedAt: now, accounts: [syntheticHidden, syntheticUnsub] + reduced.accounts)
        XCTAssertEqual(rawSnapshot.displayOrderedAccounts().count, 8)
        XCTAssertFalse(rawSnapshot.displayOrderedAccounts().contains(where: { $0.id == syntheticHidden.id || $0.id == syntheticUnsub.id }))
        XCTAssertFalse(rawSnapshot.rankedAccounts(at: now).contains(where: { $0.id == syntheticHidden.id || $0.id == syntheticUnsub.id }))
    }

    @MainActor
    func testFreshnessExpiresAtSourceOrVisibleResetBoundaryWithoutFresheningHistory() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let config = account("Fixture")
        store.accounts = [config]
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42, resetsAt: now.addingTimeInterval(80)),
                      QuotaWindow(id: "reserve", label: "每周", remainingPercent: 100, resetsAt: now.addingTimeInterval(-10), group: "reserve")],
            sourceCollectedAt: now.addingTimeInterval(-60), sourceCollectedAtPresent: true)
        var snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        var row = try XCTUnwrap(snapshot.accounts.first)
        XCTAssertEqual(row.freshUntil, now.addingTimeInterval(60))
        XCTAssertTrue(row.isFresh(at: now.addingTimeInterval(59)))
        XCTAssertFalse(row.isFresh(at: now.addingTimeInterval(60)))
        XCTAssertEqual(row.displayStatus(at: now.addingTimeInterval(60)), .stale)
        XCTAssertEqual(row.metrics.first?.value, "42%")
        store.readings[config.id]?.sourceCollectedAt = now
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertEqual(snapshot.accounts[0].freshUntil, now.addingTimeInterval(80))
        store.readings[config.id]?.sourceCollectedAt = nil
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        row = snapshot.accounts[0]
        XCTAssertEqual(row.status, .stale)
        XCTAssertNil(row.freshUntil)
        XCTAssertEqual(row.observedAt, now)
        XCTAssertEqual(row.metrics.first?.remainingPercent, 42)
        XCTAssertEqual(snapshot.generatedAt, now)
    }

    @MainActor
    func testUnknownAndAuthFailureCannotInventZeroWhileVerifiedHistoryRemainsExplicit() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let config = account("Fixture")
        store.accounts = [config]
        var snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertEqual(snapshot.accounts[0].status, .notConfigured)
        XCTAssertTrue(snapshot.accounts[0].metrics.isEmpty)
        store.readings[config.id] = AccountReading(status: .needsAuth, checkedAt: now, lastSuccessAt: nil,
            windows: [QuotaWindow(id: "zero", label: "额度", remainingPercent: 0)], credits: 0)
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertEqual(snapshot.accounts[0].status, .needsAuth)
        XCTAssertNil(snapshot.accounts[0].observedAt)
        XCTAssertTrue(snapshot.accounts[0].metrics.isEmpty)
        store.readings[config.id]?.lastSuccessAt = now.addingTimeInterval(-600)
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertEqual(snapshot.accounts[0].status, .needsAuth)
        XCTAssertEqual(snapshot.accounts[0].metrics.map(\.value), ["0%", "0 点"])
        XCTAssertFalse(snapshot.accounts[0].isFresh(at: now))
        XCTAssertNil(snapshot.accounts[0].freshUntil)
        store.readings[config.id]?.lastSuccessAt = now.addingTimeInterval(61)
        snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        XCTAssertTrue(snapshot.accounts[0].metrics.isEmpty)
        XCTAssertNil(snapshot.accounts[0].observedAt)
    }

    @MainActor
    func testProjectionDistinguishesTinyPositiveQuotasFromZeroAndRoundTrips() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        let config = account("Fixture")
        store.accounts = [config]
        let cases: [(percent: Double, amount: Double, percentText: String, amountText: String)] = [
            (0, 0, "0%", "0"),
            (-0.0, -0.0, "0%", "0"),
            (.leastNonzeroMagnitude, .leastNonzeroMagnitude, "<0.1%", "<0.01"),
            (0.001, 0.0001, "<0.1%", "<0.01"),
            (0.049, 0.0049, "<0.1%", "<0.01"),
            (0.099, 0.0099, "<0.1%", "<0.01"),
            (0.1, 0.01, "0.1%", "0.01"),
            (19.99, 0.004, "19.9%", "<0.01"),
            (49.99, 0, "49.9%", "0"),
            (99.999, 0.01, "99.9%", "0.01"),
            (100, 0, "100%", "0"),
            (12.34, 12.346, "12.3%", "12.34")
        ]
        for unit in ["tokens", "requests", "messages", "credits", "USD"] {
            for item in cases {
                store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                    windows: [QuotaWindow(id: "percent", label: "比例", remainingPercent: item.percent),
                              QuotaWindow(id: "amount", label: "余量", remainingPercent: nil, remaining: item.amount, unit: unit)],
                    credits: item.amount)
                let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
                XCTAssertEqual(snapshot.accounts[0].metrics.map(\.value), [item.percentText, item.amountText + " " + unit, item.amountText + " 点"])
                XCTAssertEqual(snapshot.accounts[0].metrics[0].remainingPercent, item.percent, "Keep the original percentage for urgency and ranking.")
                try snapshot.validate()
                try TokenBarWidgetSnapshotStore.write(snapshot, directory: fixture.state)
                XCTAssertEqual(try TokenBarWidgetSnapshotStore.read(directory: fixture.state), snapshot)
            }
        }
    }

    func testSnapshotValidationAcceptsOnlySupportedPrecisionMarkers() throws {
        var snapshot = validSnapshot()
        for value in ["<0.1%", "<0.01 点", "<0.01 tokens", "<0.01 requests", "<0.01 messages", "<0.01 credits", "<0.01 USD"] {
            snapshot.accounts[0].metrics[0].value = value
            XCTAssertNoThrow(try snapshot.validate(), value)
            let decoded = try JSONDecoder().decode(TokenBarWidgetSnapshot.self, from: JSONEncoder().encode(snapshot))
            XCTAssertEqual(decoded, snapshot)
            XCTAssertNoThrow(try decoded.validate(), value)
        }
        for value in ["<0%", "<0.01%", "<0.1 点", "<1 点", "<0.01", "<0.01 张", "<0.01 secret", "<<0.1%", "<0.1%\n"] {
            snapshot.accounts[0].metrics[0].value = value
            XCTAssertThrowsError(try snapshot.validate(), value)
        }
    }

    @MainActor
    func testWidgetAmountPrecisionMatchesRemainingCreditsWithoutGrouping() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let config = account("Synthetic")
        store.accounts = [config]
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [
            QuotaWindow(id: "weekly", label: "每周", remainingPercent: nil, remaining: 19.999, unit: "requests"),
            QuotaWindow(id: "monthly", label: "每月", remainingPercent: nil, remaining: 0.0001, unit: "credits"),
        ], credits: 1234.569)
        store.readings[config.id] = reading
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        let values = snapshot.accounts[0].metrics.map(\.value)
        XCTAssertTrue(values.contains("19.99 requests"), values.description)
        XCTAssertTrue(values.contains("<0.01 credits"), values.description)
        XCTAssertTrue(values.contains("1234.56 点"), values.description)
        XCTAssertEqual(store.readings[config.id]?.credits, 1234.569)
    }

    @MainActor
    func testUnicodeProviderAndUnsafeOptionalPlanDoNotBreakWholeSnapshot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store()
        var config = account("Never Display Name")
        config.serviceLabel = "自建助手"
        store.accounts = [config]
        store.readings[config.id] = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "window", label: "/private/source", remainingPercent: 75)], email: "invalid-email",
            planName: "Plan /private/path")
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: now))
        try snapshot.validate()
        XCTAssertEqual(snapshot.accounts[0].provider, "自建助手")
        XCTAssertNil(snapshot.accounts[0].plan)
        XCTAssertNil(snapshot.accounts[0].email)
        XCTAssertEqual(snapshot.accounts[0].metrics[0].label, "额度")
    }

    func testStoreRoundTripsPrivateAtomicFileAndEmptySnapshotReplacesOldData() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let snapshot = validSnapshot()
        try TokenBarWidgetSnapshotStore.write(snapshot, directory: fixture.state)
        XCTAssertEqual(try TokenBarWidgetSnapshotStore.read(directory: fixture.state), snapshot)
        let file = fixture.state.appendingPathComponent(TokenBarWidgetConstants.snapshotFilename)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: fixture.state.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.state.path), [TokenBarWidgetConstants.snapshotFilename])
        let empty = TokenBarWidgetSnapshot(generatedAt: now, accounts: [])
        try TokenBarWidgetSnapshotStore.write(empty, directory: fixture.state)
        XCTAssertEqual(try TokenBarWidgetSnapshotStore.read(directory: fixture.state), empty)
    }

    func testStoreRejectsCorruptOversizedUnsupportedAndSymlinkFiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.read(directory: fixture.state))
        try FileManager.default.createDirectory(at: fixture.state, withIntermediateDirectories: false)
        let file = fixture.state.appendingPathComponent(TokenBarWidgetConstants.snapshotFilename)
        try Data("invalid-json".utf8).write(to: file)
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.read(directory: fixture.state)) { XCTAssertEqual($0 as? TokenBarWidgetSnapshotError, .invalidSnapshot) }
        try Data(repeating: 32, count: TokenBarWidgetConstants.maximumBytes + 1).write(to: file)
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.read(directory: fixture.state)) { XCTAssertEqual($0 as? TokenBarWidgetSnapshotError, .oversizedSnapshot) }
        var unsupported = validSnapshot(); unsupported.schemaVersion = 2
        try JSONEncoder().encode(unsupported).write(to: file)
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.read(directory: fixture.state)) { XCTAssertEqual($0 as? TokenBarWidgetSnapshotError, .invalidSnapshot) }
        let other = fixture.root.appendingPathComponent("other.json")
        try JSONEncoder().encode(validSnapshot()).write(to: other)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.read(directory: fixture.state)) { XCTAssertEqual($0 as? TokenBarWidgetSnapshotError, .unavailableFile) }
    }

    func testStoreValidationRejectsUnsafeOrUnboundedDisplayFieldsBeforeWriting() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var invalid = validSnapshot()
        invalid.accounts[0].metrics[0].remainingPercent = 101
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        invalid = validSnapshot(); invalid.accounts[0].provider = "/private/path"
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        invalid = validSnapshot(); invalid.accounts[0].metrics[0].value = "Bearer private"
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        invalid = validSnapshot(); invalid.accounts[0].freshUntil = now.addingTimeInterval(121)
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        invalid = validSnapshot(); invalid.accounts[0].observedAt = nil
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        invalid = validSnapshot(); invalid.accounts[0].metrics = (0..<4).map { TokenBarWidgetMetric(id: "window-\($0)", label: "额度", value: "42%", remainingPercent: 42) }
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        invalid = validSnapshot(); invalid.accounts = (0..<31).map { _ in var row = invalid.accounts[0]; row.id = UUID(); return row }
        XCTAssertThrowsError(try TokenBarWidgetSnapshotStore.write(invalid, directory: fixture.state))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.path))
    }

    private func validSnapshot() -> TokenBarWidgetSnapshot {
        TokenBarWidgetSnapshot(generatedAt: now, accounts: [TokenBarWidgetAccount(id: UUID(), email: "fixture@example.test", provider: "Codex", plan: "Pro 25x",
            status: .connected, observedAt: now, freshUntil: now.addingTimeInterval(120),
            metrics: [TokenBarWidgetMetric(id: "weekly", label: "每周", value: "42%", remainingPercent: 42)])])
    }

    private func account(_ name: String) -> AccountConfig {
        AccountConfig(provider: .snapshot, name: name, method: .snapshotFile, location: "/fixture/unused.json", serviceLabel: "Codex")
    }

    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let suite: String
        var state: URL { root.appendingPathComponent("state") }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-WidgetSnapshotTests-\(UUID().uuidString)")
            suite = "TokenBar.WidgetSnapshotTests." + UUID().uuidString
            defaults = UserDefaults(suiteName: suite)!
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }

        @MainActor func store() -> AppStore {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [WidgetNoNetworkProtocol.self]
            let client = ProviderClient(sessionConfiguration: configuration, credentialReader: { _, _ in
                XCTFail("Projection must not read credentials"); throw ProviderError.needsAuth
            }, credentialKeychain: OAuthFakeKeychain(), sshReader: { _ in
                XCTFail("Projection must not start SSH"); throw ProviderError.unavailable
            })
            return AppStore(directory: state, client: client, startTimers: false, defaults: defaults)
        }

        func remove() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private final class WidgetNoNetworkProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Projection must not perform network requests")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
