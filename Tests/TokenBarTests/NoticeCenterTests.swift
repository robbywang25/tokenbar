import Foundation
import XCTest
@testable import TokenBar

final class NoticeCenterTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-02T12:00:00Z")!
    private let utc = TimeZone(secondsFromGMT: 0)!
    private func fixture(_ body: (URL, UserDefaults) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "NoticeCenterTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        try body(root, defaults)
    }
    private func reading(_ account: AccountConfig, percent: Double = 94) -> AccountReading {
        AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: percent,
                resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-601_200))])
    }
    private func center(_ root: URL, _ defaults: UserDefaults, state: QuotaInsightState = QuotaInsightState(),
                        preferences: QuotaInsightPreferences = QuotaInsightPreferences()) -> NoticeCenter {
        NoticeCenter(persistence: PersistenceStore(directory: root), defaults: defaults,
            insightPreferences: preferences, insightState: state)
    }
    private func take(_ center: NoticeCenter, account: AccountConfig, reading: AccountReading,
                      state: QuotaInsightState = QuotaInsightState(), at: Date? = nil) -> MenuBarNotice? {
        center.takeNext(accounts: [account], readings: [account.id: reading], insightState: state,
            insightPreferences: QuotaInsightPreferences(), now: at ?? now, timeZone: utc, identity: { _ in "测试账号" })
    }

    func testLargeQueuePreservesPriorityPreferencesReceiptsAndFirstEnabledDuplicate() throws {
        try fixture { root, defaults in
            var accounts = (0..<997).map { i in
                AccountConfig(provider: .codex, name: "Filler \(i)", method: .localFile, location: "/fixture/\(i)")
            }
            let target = AccountConfig(provider: .codex, name: "First enabled", method: .localFile, location: "/fixture/target")
            var disabled = target; disabled.enabled = false; disabled.name = "Disabled duplicate"
            var duplicate = target; duplicate.name = "Later enabled"
            accounts.insert(disabled, at: 0)
            accounts.append(target); accounts.append(duplicate)
            var low = reading(target, percent: 5)
            var hourly = low.windows[0]; hourly.id = "hourly"
            hourly.resetsAt = now.addingTimeInterval(1800)
            low.windows.append(hourly)
            var state = QuotaInsightState()
            state.update(accounts: [target], readings: [target.id: low], preferences: QuotaInsightPreferences(), now: now)
            let lowEvent = try XCTUnwrap(state.events.first)
            var reset = lowEvent; reset.kind = .reset; reset.id = "reset"
            var earlier = lowEvent; earlier.id = "earlier"; earlier.windowID = "hourly"
            earlier.deadline = hourly.resetsAt
            var login = lowEvent; login.kind = .authentication; login.id = "login"
            login.deadline = now.addingTimeInterval(-1)
            var missing = lowEvent; missing.accountID = UUID(); missing.id = "missing"
            var inactive = lowEvent; inactive.accountID = accounts[1].id; inactive.id = "disabled"
            accounts[1].enabled = false
            var inactiveReading = reading(accounts[1], percent: 5)
            inactiveReading.status = .needsAuth
            let readings = [target.id: low, accounts[1].id: inactiveReading, missing.accountID: low]
            state.events = [missing, inactive, login, reset, lowEvent, earlier]
            let center = center(root, defaults)
            center.updatePreferences(NoticePreferences(useBeforeReset: false, lowBalance: true, newCycle: false,
                quietStart: 0, quietEnd: 0))
            func deliver(_ kind: NoticeKind? = nil, using center: NoticeCenter) -> MenuBarNotice? {
                center.takeNext(accounts: accounts, readings: readings, insightState: state,
                    insightPreferences: QuotaInsightPreferences(), now: now, timeZone: utc,
                    only: kind, identity: { $0.name })
            }
            XCTAssertNil(deliver(.newCycle, using: center))
            XCTAssertTrue(center.receipts.isEmpty)
            let first = try XCTUnwrap(deliver(using: center))
            XCTAssertEqual(first.kind, .lowBalance)
            XCTAssertTrue(first.title.hasPrefix("First enabled ·"))
            XCTAssertEqual(first.message, earlier.message(windowLabel: hourly.label))
            XCTAssertEqual(deliver(using: center)?.message, lowEvent.message(windowLabel: low.windows[0].label))
            XCTAssertNil(deliver(using: center))
            var prefs = center.preferences; prefs.newCycle = true
            center.updatePreferences(prefs)
            XCTAssertEqual(deliver(using: center)?.kind, .newCycle)
            XCTAssertNil(deliver(using: center))
            XCTAssertEqual(center.receipts.count, 3)
            let restored = self.center(root, defaults)
            XCTAssertNil(deliver(using: restored))
            // A new center permits both kinds: equal deadlines retain event order.
            let fresh = self.center(root.appendingPathComponent("fresh"), defaults)
            XCTAssertEqual(deliver(using: fresh)?.message, earlier.message(windowLabel: hourly.label))
            XCTAssertEqual(deliver(using: fresh)?.kind, .newCycle)
            XCTAssertEqual(deliver(using: fresh)?.kind, .lowBalance)
            XCTAssertNil(deliver(using: fresh))
        }
    }

    func testManyPendingEventsDoNotRescanLargeAccountList() throws {
        try fixture { root, defaults in
            let accounts = (0..<1000).map { i in
                AccountConfig(provider: .codex, name: "Fixture \(i)", method: .localFile, location: "/fixture/\(i)")
            }
            let center = center(root, defaults)
            center.updatePreferences(NoticePreferences(useBeforeReset: false, lowBalance: true, quietStart: 0, quietEnd: 0))
            let event = QuotaInsightEvent(id: "pending", accountID: accounts.last!.id, identity: "fixture",
                kind: .low, createdAt: now)
            var single = QuotaInsightState(); single.events = [event]
            var full = single
            full.events = (0..<100).map { i in var next = event; next.id = "pending-\(i)"; return next }
            // Missing readings leave all events pending and isolate account lookup
            // from candidate formatting, receipt hashing and disk writes.
            func scan(_ state: QuotaInsightState) -> MenuBarNotice? {
                center.takeNext(accounts: accounts, readings: [:], insightState: state,
                    insightPreferences: QuotaInsightPreferences(), now: now, timeZone: utc, identity: { $0.name })
            }
            XCTAssertNil(scan(single)); XCTAssertNil(scan(full))
            func median(_ state: QuotaInsightState) -> Double {
                (0..<5).map { _ in
                    let start = DispatchTime.now().uptimeNanoseconds
                    for _ in 0..<20 { _ = scan(state) }
                    return Double(DispatchTime.now().uptimeNanoseconds - start) / 20
                }.sorted()[2]
            }
            let singleCost = median(single), fullCost = median(full)
            XCTAssertLessThan(fullCost, singleCost * 12,
                "100 events vs one event: \(fullCost / singleCost)x; enabled accounts must be indexed")
            XCTAssertTrue(center.receipts.isEmpty)
        }
    }

    func testEveryInsightNoticeMatchesSharedFormatterByteForByte() throws {
        for kind: QuotaInsightEvent.Kind in [.low, .reset, .expiry, .authentication] {
            for label in ["每周 · 模型", ""] {
                try fixture { root, defaults in
                    let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
                    var r = reading(account, percent: 5)
                    r.windows[0].label = label
                    var state = QuotaInsightState()
                    state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
                    var event = try XCTUnwrap(state.events.first)
                    event.kind = kind
                    if kind == .authentication { r.status = .needsAuth; event.windowID = nil }
                    if kind == .expiry {
                        r.resetCards = [ResetCard(status: "available", expiresAt: event.deadline)]
                        event.windowID = nil
                    }
                    state.events = [event]
                    let center = center(root, defaults)
                    center.updatePreferences(NoticePreferences(useBeforeReset: false, lowBalance: true, newCycle: true,
                        resetCardExpiry: true, needsLogin: true, quietStart: 0, quietEnd: 0))
                    let notice = try XCTUnwrap(take(center, account: account, reading: r, state: state))
                    let expected = event.message(windowLabel: event.windowID == nil ? "额度" : label)
                    XCTAssertEqual(Array(notice.message.utf8), Array(expected.utf8), "\(kind)")
                }
            }
        }
    }

    func testSharedInsightFormatterHandlesAllKindsAndMissingValues() {
        var event = QuotaInsightEvent(id: "fixture", accountID: UUID(), identity: "fixture", kind: .low, createdAt: now)
        for label in ["额度", "每周 · 模型", ""] {
            for (remaining, threshold) in [(nil, nil), (0.0, 10), (12.34, 20), (100.0, 20)] as [(Double?, Int?)] {
                event.remaining = remaining; event.threshold = threshold
                let value = remaining?.formatted(.number.precision(.fractionLength(0...1))) ?? "—"
                let expected = label + "剩余 " + value + "%（低于 " + (threshold.map { String($0) } ?? "—") + "%）"
                XCTAssertEqual(Array(event.message(windowLabel: label).utf8), Array(expected.utf8))
                XCTAssertFalse(event.message(windowLabel: label).contains("低于 0%"))
            }
            event.kind = .reset
            XCTAssertEqual(Array(event.message(windowLabel: label).utf8), Array((label + "已确认进入新周期").utf8))
            event.kind = .authentication
            XCTAssertEqual(Array(event.message(windowLabel: label).utf8), Array("需要重新登录额度来源".utf8))
            event.kind = .expiry
            for deadline in [nil, now] {
                event.deadline = deadline
                let expected = "重置卡将于 " + (deadline?.formatted(date: .abbreviated, time: .shortened) ?? "未提供") + " 到期"
                XCTAssertEqual(Array(event.message(windowLabel: label).utf8), Array(expected.utf8))
            }
            event.kind = .low
        }
    }

    func testQuietHoursMatchForEveryStartEndHourAndMinuteBoundary() {
        for offset in [0, 8 * 3600, -7 * 3600] {
            let zone = TimeZone(secondsFromGMT: offset)!
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            let midnight = calendar.startOfDay(for: now)
            for start in 0..<24 {
                for end in 0..<24 {
                    let notices = NoticePreferences(quietStart: start, quietEnd: end)
                    let insights = QuotaInsightPreferences(quietStart: start, quietEnd: end)
                    for hour in 0..<24 {
                        let expected = (hour - start + 24) % 24 < (end - start + 24) % 24
                        for minute in [0, 1, 59] {
                            let date = midnight.addingTimeInterval(Double(hour * 3600 + minute * 60))
                            XCTAssertEqual(notices.isQuiet(at: date, timeZone: zone), expected, "\(start)–\(end) at \(hour):\(minute)")
                            XCTAssertEqual(insights.isQuiet(at: date, timeZone: zone), expected, "\(start)–\(end) at \(hour):\(minute)")
                        }
                    }
                }
            }
        }
    }

    func testAllKindsShareMasterSwitchAndQuietHours() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            let center = center(root, defaults)
            var preferences = center.preferences; preferences.quietStart = 10; preferences.quietEnd = 14
            center.updatePreferences(preferences)
            XCTAssertNil(take(center, account: account, reading: reading(account)))
            preferences.quietEnd = preferences.quietStart; preferences.enabled = false
            center.updatePreferences(preferences)
            XCTAssertNil(take(center, account: account, reading: reading(account)))
            preferences.enabled = true; center.updatePreferences(preferences)
            XCTAssertEqual(take(center, account: account, reading: reading(account))?.kind, .useBeforeReset)
        }
    }

    func testLegacyPreferencesMigrateEveryKindAndQuietHours() throws {
        try fixture { root, defaults in
            defaults.set(false, forKey: "expiryAlertsEnabled.v1")
            let legacy = QuotaInsightPreferences(quietStart: 13, quietEnd: 15, passiveNotices: true)
            let migrated = center(root, defaults, preferences: legacy)
            XCTAssertTrue(migrated.preferences.enabled)
            XCTAssertFalse(migrated.preferences.useBeforeReset)
            XCTAssertTrue(migrated.preferences.lowBalance && migrated.preferences.newCycle)
            XCTAssertTrue(migrated.preferences.resetCardExpiry && migrated.preferences.needsLogin)
            XCTAssertEqual(migrated.preferences.quietStart, 13)
            XCTAssertEqual(migrated.preferences.quietEnd, 15)
            XCTAssertEqual(migrated.preferences.resetHours, 24)
            XCTAssertEqual(migrated.preferences.resetMinimumPercent, 20)
            var preferences = migrated.preferences; preferences.needsLogin = false; preferences.enabled = false
            migrated.updatePreferences(preferences)
            XCTAssertEqual(center(root, defaults).preferences, preferences)
        }
    }

    func testExistingUnifiedPreferencesGainDefaultThresholdsWithoutChangingSwitches() throws {
        try fixture { root, defaults in
            let previous = Data(#"{"enabled":false,"useBeforeReset":false,"lowBalance":true,"newCycle":true,"resetCardExpiry":false,"needsLogin":true,"quietStart":9,"quietEnd":17}"#.utf8)
            defaults.set(previous, forKey: NoticeCenter.preferencesKey)
            let migrated = center(root, defaults)
            let expected = NoticePreferences(enabled: false, useBeforeReset: false, lowBalance: true, newCycle: true,
                resetCardExpiry: false, needsLogin: true, quietStart: 9, quietEnd: 17)
            XCTAssertEqual(migrated.preferences, expected)
            migrated.updatePreferences(migrated.preferences)
            XCTAssertEqual(center(root, defaults).preferences, expected)
        }
    }

    func testInvalidResetThresholdPreferencesFallBackToDefaults() throws {
        try fixture { root, defaults in
            let center = center(root, defaults)
            for hours in [Int.min, -1, 0, 3, 25, Int.max] {
                var prefs = center.preferences; prefs.resetHours = hours
                center.updatePreferences(prefs)
                XCTAssertEqual(center.preferences.resetHours, 24)
            }
            for percent in [Int.min, -1, 0, 9, 15, 81, 100, Int.max] {
                var prefs = center.preferences; prefs.resetMinimumPercent = percent
                center.updatePreferences(prefs)
                XCTAssertEqual(center.preferences.resetMinimumPercent, 20)
            }
            for hours in NoticePreferences.resetHourOptions {
                for percent in stride(from: 10, through: 80, by: 10) {
                    var prefs = center.preferences; prefs.resetHours = hours; prefs.resetMinimumPercent = percent
                    center.updatePreferences(prefs)
                    XCTAssertEqual(self.center(root, defaults).preferences, prefs)
                }
            }
        }
    }

    func testResetThresholdChangesPersistWithoutReplayingAnAlreadyDeliveredCycle() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            var r = reading(account, percent: 40)
            let reset = now.addingTimeInterval(6 * 3600)
            r.windows[0].resetsAt = reset
            r.windows[0].startsAt = reset.addingTimeInterval(-7 * 86400)
            let center = center(root, defaults)
            var prefs = center.preferences
            prefs.quietEnd = prefs.quietStart; prefs.resetHours = 2; prefs.resetMinimumPercent = 40
            center.updatePreferences(prefs)
            XCTAssertNil(take(center, account: account, reading: r))
            prefs.resetHours = 6; prefs.resetMinimumPercent = 50
            center.updatePreferences(prefs)
            XCTAssertNil(take(center, account: account, reading: r))
            prefs.resetMinimumPercent = 40; center.updatePreferences(prefs)
            XCTAssertEqual(take(center, account: account, reading: r)?.kind, .useBeforeReset)
            prefs.resetHours = 24; prefs.resetMinimumPercent = 10
            center.updatePreferences(prefs)
            XCTAssertNil(take(center, account: account, reading: r))
            let restored = self.center(root, defaults)
            XCTAssertEqual(restored.preferences, prefs)
            XCTAssertNil(take(restored, account: account, reading: r))
            let next = now.addingTimeInterval(7 * 86400)
            r.checkedAt = next; r.lastSuccessAt = next
            r.windows[0].startsAt = reset; r.windows[0].resetsAt = reset.addingTimeInterval(7 * 86400)
            XCTAssertEqual(take(restored, account: account, reading: r, at: next)?.kind, .useBeforeReset)
            XCTAssertNil(take(restored, account: account, reading: r, at: next))
            XCTAssertEqual(restored.receipts.count, 2)
        }
    }

    func testMinimumResetThresholdDeliversAtExactlyTenPercentAndDeduplicates() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            var r = reading(account, percent: 9.999)
            let center = center(root, defaults)
            var prefs = center.preferences
            prefs.quietStart = 0; prefs.quietEnd = 0; prefs.resetHours = 1; prefs.resetMinimumPercent = 10
            center.updatePreferences(prefs)
            XCTAssertNil(take(center, account: account, reading: r))
            r.windows[0].remainingPercent = 10
            XCTAssertEqual(take(center, account: account, reading: r)?.kind, .useBeforeReset)
            XCTAssertEqual(center.receipts.count, 1)
            XCTAssertNil(take(self.center(root, defaults), account: account, reading: r))
        }
    }

    func testResetLeadTimeUsesElapsedHoursAcrossTimeZonesAndDaylightSaving() throws {
        let instant = ISO8601DateFormatter().date(from: "2026-03-08T09:30:00Z")!
        // Los Angeles skips from 01:59 to 03:00 during this absolute one-hour interval.
        for zoneID in ["UTC", "Asia/Singapore", "America/Los_Angeles"] {
            try fixture { root, defaults in
                let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
                var r = reading(account, percent: 80)
                r.checkedAt = instant; r.lastSuccessAt = instant
                r.windows[0].startsAt = instant.addingTimeInterval(-7 * 86400)
                r.windows[0].resetsAt = instant.addingTimeInterval(3601)
                let center = center(root, defaults)
                var prefs = center.preferences
                prefs.quietStart = 0; prefs.quietEnd = 0; prefs.resetHours = 1; prefs.resetMinimumPercent = 80
                center.updatePreferences(prefs)
                func deliver() -> MenuBarNotice? {
                    center.takeNext(accounts: [account], readings: [account.id: r], insightState: QuotaInsightState(),
                        insightPreferences: QuotaInsightPreferences(), now: instant, timeZone: TimeZone(identifier: zoneID)!,
                        identity: { _ in "测试账号" })
                }
                XCTAssertNil(deliver(), zoneID)
                r.windows[0].resetsAt = instant.addingTimeInterval(3600)
                XCTAssertEqual(deliver()?.kind, .useBeforeReset, zoneID)
            }
        }
    }

    func testLegacyExpiryReceiptsMigrateWithoutRefiringAcrossRestartAndDisable() throws {
        try fixture { root, defaults in
            var account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            let r = reading(account), reset = now.addingTimeInterval(3600)
            let old: [[String: Any]] = [["id": account.id.uuidString + "/weekly@" + String(reset.timeIntervalSince1970),
                                        "resetsAt": reset.timeIntervalSinceReferenceDate]]
            defaults.set(try JSONSerialization.data(withJSONObject: old), forKey: "expiryNoticeReceipts.v1")
            let migrated = center(root, defaults)
            XCTAssertFalse(migrated.readFailed)
            XCTAssertNil(take(migrated, account: account, reading: r))
            XCTAssertEqual(migrated.receipts.count, 1)
            account.enabled = false
            XCTAssertNil(take(migrated, account: account, reading: r))
            account.enabled = true
            XCTAssertNil(take(center(root, defaults), account: account, reading: r))
            let data = try Data(contentsOf: root.appendingPathComponent("notice-receipts.json"))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Fixture"))
        }
    }

    func testUnifiedQueueKeepsKindsAndThresholdsIndependentAndDeduplicatesEachThresholdPerCycle() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            let r = reading(account, percent: 5)
            var state = QuotaInsightState()
            state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
            let center = center(root, defaults)
            var prefs = center.preferences; prefs.lowBalance = true; center.updatePreferences(prefs)
            XCTAssertEqual(take(center, account: account, reading: r, state: state)?.kind, .lowBalance)
            XCTAssertNil(take(center, account: account, reading: r, state: state))
            state.events[0].id = String(repeating: "b", count: 64)
            state.events[0].threshold = 20
            XCTAssertEqual(take(center, account: account, reading: r, state: state)?.kind, .lowBalance)
            XCTAssertNil(take(center, account: account, reading: r, state: state))
            XCTAssertEqual(center.receipts.count, 2)
            XCTAssertNil(take(self.center(root, defaults), account: account, reading: r, state: state))
        }
    }

    func testUnknownLowQuotaCycleKeepsThresholdsIndependentAcrossDeliveryMigrationAndPriming() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            var r = reading(account, percent: 15); r.windows[0].resetsAt = nil
            var state = QuotaInsightState()
            state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
            let first = state
            let delivered = center(root, defaults)
            var preferences = delivered.preferences; preferences.lowBalance = true
            delivered.updatePreferences(preferences)
            // The per-kind switch works independently of the old passive flag.
            XCTAssertEqual(take(delivered, account: account, reading: r, state: state)?.kind, .lowBalance)
            let next = now.addingTimeInterval(10)
            r.windows[0].remainingPercent = 5; r.lastSuccessAt = next; r.checkedAt = next
            state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: next)
            XCTAssertEqual(state.events.count, 2)
            XCTAssertEqual(take(delivered, account: account, reading: r, state: state, at: next)?.kind, .lowBalance)
            XCTAssertNil(take(delivered, account: account, reading: r, state: state, at: next))
            XCTAssertEqual(delivered.receipts.count, 2)
            var legacy = first; legacy.notified = Set(first.events.map(\.id))
            let migrated = center(root.appendingPathComponent("migrated"), defaults, state: legacy)
            XCTAssertEqual(take(migrated, account: account, reading: r, state: state, at: next)?.kind, .lowBalance)
            let primed = center(root.appendingPathComponent("primed"), defaults)
            XCTAssertTrue(primed.primeExisting(state: first, now: now))
            XCTAssertEqual(take(primed, account: account, reading: r, state: state, at: next)?.kind, .lowBalance)
        }
    }

    func testAuthenticationWithoutDeadlineRetainsIndependentLoginEpisodes() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            var r = reading(account, percent: 90); r.status = .needsAuth
            var state = QuotaInsightState()
            let prefs = QuotaInsightPreferences()
            state.update(accounts: [account], readings: [account.id: r], preferences: prefs, now: now)
            let center = center(root, defaults)
            var preferences = center.preferences; preferences.needsLogin = true
            center.updatePreferences(preferences)
            XCTAssertEqual(take(center, account: account, reading: r, state: state)?.kind, .needsLogin)
            r.status = .connected
            state.update(accounts: [account], readings: [account.id: r], preferences: prefs, now: now.addingTimeInterval(5))
            r.status = .needsAuth
            let next = now.addingTimeInterval(10)
            state.update(accounts: [account], readings: [account.id: r], preferences: prefs, now: next)
            XCTAssertEqual(take(center, account: account, reading: r, state: state, at: next)?.kind, .needsLogin)
            XCTAssertEqual(center.receipts.count, 2)
        }
    }

    func testLegacyLowBalanceReceiptSuppressesTwentyPercentAfterEventEvictionButAllowsTenPercent() throws {
        for knownCycle in [true, false] {
            try fixture { root, defaults in
                let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
                var r = reading(account, percent: 15)
                if !knownCycle { r.windows[0].resetsAt = nil }
                let cycle = r.windows[0].resetsAt ?? Date(timeIntervalSince1970: 0)
                let receipt = NoticeCenter.Receipt(key: NoticeCenter.key(account.id, window: "weekly", cycle: cycle, kind: .lowBalance),
                    retainUntil: now.addingTimeInterval(86_400))
                try PersistenceStore(directory: root).save([receipt], to: NoticeCenter.receiptFile)
                let center = center(root, defaults)
                var prefs = center.preferences; prefs.lowBalance = true; prefs.useBeforeReset = false
                center.updatePreferences(prefs)
                var state = QuotaInsightState()
                state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
                XCTAssertEqual(state.events.first?.threshold, 20)
                XCTAssertNil(take(center, account: account, reading: r, state: state))
                r.windows[0].remainingPercent = 5
                state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
                let notice = take(center, account: account, reading: r, state: state)
                XCTAssertEqual(notice?.kind, .lowBalance)
                XCTAssertTrue(notice?.message.contains("低于 10%") == true)
                XCTAssertNil(take(center, account: account, reading: r, state: state))
                XCTAssertNil(take(self.center(root, defaults), account: account, reading: r, state: state))
            }
        }
    }

    func testNotifiedLegacyInsightMigratesToCycleKeyEvenWhenEventIDChanges() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            let r = reading(account, percent: 5)
            var state = QuotaInsightState()
            state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
            state.notified.insert(try XCTUnwrap(state.events.first?.id))
            let center = center(root, defaults, state: state, preferences: QuotaInsightPreferences(passiveNotices: true))
            state.notified = []; state.events[0].id = String(repeating: "c", count: 64)
            XCTAssertNil(take(center, account: account, reading: r, state: state))
            XCTAssertEqual(center.receipts.count, 1)
        }
    }

    func testPrimingPersistsOnlyCanonicalReceiptsBeforeStartupSuppression() throws {
        try fixture { root, defaults in
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            let r = reading(account, percent: 5)
            var state = QuotaInsightState()
            state.update(accounts: [account], readings: [account.id: r], preferences: QuotaInsightPreferences(), now: now)
            let center = center(root, defaults, preferences: QuotaInsightPreferences(passiveNotices: true))
            XCTAssertTrue(center.primeExisting(state: state, now: now))
            XCTAssertEqual(center.receipts.count, 1)
            XCTAssertNil(take(center, account: account, reading: r, state: state))
            let restored = self.center(root, defaults, preferences: QuotaInsightPreferences(passiveNotices: true))
            XCTAssertNil(take(restored, account: account, reading: r, state: state))
        }
    }

    @MainActor
    func testCloudNoticePreferencesRoundTripKeepsLocalInboxFiltersAndLegacyKeysReadable() throws {
        try fixture { sourceRoot, sourceDefaults in
            try fixture { targetRoot, targetDefaults in
                let source = AppStore(directory: sourceRoot, startTimers: false, defaults: sourceDefaults)
                let target = AppStore(directory: targetRoot, startTimers: false, defaults: targetDefaults)
                var notices = NoticePreferences()
                notices.enabled = false; notices.useBeforeReset = false; notices.lowBalance = true
                notices.newCycle = true; notices.needsLogin = true; notices.quietStart = 9; notices.quietEnd = 11
                notices.resetHours = 2; notices.resetMinimumPercent = 70
                source.storeInsights.updateNoticePreferences(notices)
                var local = target.insightPreferences; local.codingOnly = true; local.filter = .favorites
                target.storeInsights.updateInsightPreferences(local)
                let records = try source.storeCloudSync.exportCloudRecords()
                XCTAssertNil(records["s:quotaInsightPreferences"])
                try target.storeCloudSync.applyCloudRecords(records, switches: false)
                XCTAssertNotEqual(target.noticePreferences, notices)
                try target.storeCloudSync.applyCloudRecords(records, switches: true)
                XCTAssertEqual(target.noticePreferences, notices)
                XCTAssertTrue(target.insightPreferences.codingOnly)
                XCTAssertEqual(target.insightPreferences.filter, .favorites)
                let restored = AppStore(directory: targetRoot, startTimers: false, defaults: targetDefaults)
                XCTAssertEqual(restored.noticePreferences, notices)
                try target.storeCloudSync.applyCloudRecords(["s:expiryAlertsEnabled": .object(["value": .bool(true)])], switches: true)
                XCTAssertTrue(target.noticePreferences.useBeforeReset)
                let legacy = QuotaInsightPreferences(quietStart: 12, quietEnd: 14, passiveNotices: true)
                try target.storeCloudSync.applyCloudRecords(["s:quotaInsightPreferences": .object(["value": try SyncJSON.encode(legacy)])], switches: true)
                XCTAssertTrue(target.noticePreferences.lowBalance && target.noticePreferences.newCycle)
                XCTAssertTrue(target.noticePreferences.resetCardExpiry && target.noticePreferences.needsLogin)
                XCTAssertEqual(target.noticePreferences.quietStart, 12)
                XCTAssertEqual(target.noticePreferences.quietEnd, 14)
                XCTAssertTrue(target.insightPreferences.codingOnly)
                XCTAssertEqual(target.insightPreferences.filter, .favorites)
            }
        }
    }

    @MainActor
    func testStartupReceiptWriteFailureBlocksDeliveryAndPreservesIndependentIssues() throws {
        try fixture { root, defaults in
            let store = AppStore(directory: root, startTimers: false, defaults: defaults)
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            let r = reading(account, percent: 5)
            store.accounts = [account]; store.readings = [account.id: r]
            store.insightState.update(accounts: [account], readings: [account.id: r], preferences: store.insightPreferences, now: now)
            store.insightState.notified.insert(try XCTUnwrap(store.insightState.events.first?.id))
            var notices = NoticePreferences(); notices.lowBalance = true; notices.quietEnd = notices.quietStart
            store.storeInsights.updateNoticePreferences(notices)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let victim = root.appendingPathComponent("protected.json")
            let bytes = Data("synthetic protected state".utf8); try bytes.write(to: victim)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("notice-receipts.json"), withDestinationURL: victim)
            store.setIssue(.insightsWriteFailed, "提醒观察记录写入失败")
            XCTAssertNil(store.storeInsights.takeNextNotice(at: now))
            XCTAssertFalse(store.insightsPrimed)
            XCTAssertFalse(store.insightState.notified.isEmpty)
            XCTAssertTrue(store.issues.contains { $0.key == .noticeReceiptsWriteFailed })
            XCTAssertTrue(store.issues.contains { $0.key == .insightsWriteFailed })
            XCTAssertEqual(try Data(contentsOf: victim), bytes)
        }
    }

    func testUnreadableReceiptsArePreservedAndNoNoticeIsConsumed() throws {
        try fixture { root, defaults in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("notice-receipts.json")
            let bytes = Data("broken".utf8); try bytes.write(to: file)
            let center = center(root, defaults)
            let account = AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: "/fixture")
            XCTAssertTrue(center.readFailed)
            XCTAssertNil(take(center, account: account, reading: reading(account)))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }
}
