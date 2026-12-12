import Foundation
import XCTest
@testable import TokenBar

final class LocalQuotaHistoryTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let account = AccountConfig(provider: .codex, name: "Synthetic", method: .localFile, location: "/fixture/unused.json")
    private func sample(_ seconds: Double, _ remaining: Double, owner: String = "alpha") -> AccountReading {
        let time = base.addingTimeInterval(seconds)
        return AccountReading(status: .connected, checkedAt: time, lastSuccessAt: time,
                              windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: remaining)],
                              email: "first@example.test", identityKey: AccountIdentity.verifiedKey(provider: "codex", accountID: owner))
    }

    func testOnlyFreshVerifiedDirectPercentageSamplesWithoutUpstreamHistoryAreEligible() throws {
        var history = LocalQuotaHistory()
        let reading = sample(0, 90)
        var config = account
        for provider in [ProviderKind.snapshot, .grok] {
            config.provider = provider
            XCTAssertFalse(history.record(reading, account: config, now: base))
        }
        config = account
        config.enabled = false
        XCTAssertFalse(history.record(reading, account: config, now: base))
        XCTAssertFalse(history.record(reading, account: account, now: base.addingTimeInterval(120)))
        var fallback = reading
        fallback.identityKey = AccountIdentity.locationKey(provider: "codex", location: account.location)
        XCTAssertFalse(history.record(fallback, account: account, now: base))
        for mutation in 0...8 {
            var excluded = reading
            switch mutation {
            case 0: excluded.windows[0].group = "reserve"
            case 1: excluded.windows[0].unlimited = true
            case 2: excluded.windows[0].unit = "tokens"
            case 3: excluded.windows[0].remainingPercent = 120
            case 4: excluded.windows[0].group = "additional"
            case 5: excluded.windows.append(reading.windows[0])
            case 6: excluded.sourceCollectedAtPresent = true
            case 7: excluded.status = .needsAuth
            default:
                excluded.windows[0].usageTrend = QuotaUsageTrend(status: "ready", from: base.addingTimeInterval(-3600),
                    to: base, bucketSeconds: 300, balancePoints: [], coverageSeconds: 0)
            }
            XCTAssertFalse(history.record(excluded, account: account, now: base), "case \(mutation)")
            XCTAssertEqual(history.projecting(excluded, account: account, range: .hour, now: base), excluded,
                           "Upstream history and raw readings are preserved")
        }
        XCTAssertTrue(history.series.isEmpty)
    }

    func testSameMinuteCorrectionsRetainRealTimesAndOnlyCountObservedSegments() throws {
        var history = LocalQuotaHistory()
        func record(_ seconds: Double, _ value: Double) {
            let input = sample(seconds, value)
            history.record(input, account: account, now: input.checkedAt)
        }
        record(0, 90)
        record(10, 87)
        record(60, 85)
        record(60, 50)
        record(40, 40)
        record(120, 85)
        let afterGap = sample(480, 12)
        history.record(afterGap, account: account, now: afterGap.checkedAt)
        let displayed = history.projecting(afterGap, account: account, range: .hour, now: afterGap.checkedAt)
        let trend = try XCTUnwrap(displayed.windows.first?.usageTrend)
        XCTAssertEqual(trend.balancePoints.map(\.remaining), [87, 85, 85, 12])
        XCTAssertEqual(trend.balancePoints.map(\.connect), [false, true, true, false])
        XCTAssertEqual(trend.totalUsed, 2)
        XCTAssertEqual(trend.coverageSeconds, 110)
        XCTAssertEqual(trend.observedAt, afterGap.lastSuccessAt)
        XCTAssertNil(afterGap.windows.first?.usageTrend)
    }

    func testMissingEmailDoesNotEraseStableIdentityButConflictingMetadataCannotInherit() throws {
        var history = LocalQuotaHistory()
        let first = sample(0, 90)
        history.record(first, account: account, now: base)
        var noMail = sample(60, 80)
        noMail.email = nil
        history.record(noMail, account: account, now: noMail.checkedAt)
        let next = sample(120, 70)
        history.record(next, account: account, now: next.checkedAt)
        XCTAssertEqual(history.series.values.first?.points.count, 3)
        for change in 0...4 {
            var updated = sample(180, 50)
            var config = account
            switch change {
            case 0: updated.email = "other@example.test"
            case 1: updated.identityKey = AccountIdentity.verifiedKey(provider: "codex", accountID: "other")
            case 2: updated.resetHistoryIdentity = UUID().uuidString
            case 3: config.location += ".other"
            default: updated.windows[0].model = "other"
            }
            var copy = history
            XCTAssertNil(copy.projecting(updated, account: config, range: .hour, now: updated.checkedAt).windows.first?.usageTrend)
            copy.record(updated, account: config, now: updated.checkedAt)
            let display = copy.projecting(updated, account: config, range: .hour, now: updated.checkedAt)
            XCTAssertEqual(display.windows.first?.usageTrend?.balancePoints.count, 1)
        }
    }

    func testResetBalanceIncreaseAndFailureBreakLinesEvenDuringFastRecovery() throws {
        var history = LocalQuotaHistory()
        var previous = sample(0, 90)
        previous.windows[0].resetsAt = base.addingTimeInterval(55)
        history.record(previous, account: account, now: base)
        for (second, value) in [(60.0, 80.0), (120, 88), (180, 87), (240, 0)] {
            var reading = sample(second, value)
            if second == 240 {
                var failed = sample(180, 87)
                failed.status = .unavailable
                history.record(failed, account: account, now: reading.checkedAt)
                let retained = history.projecting(failed, account: account, range: .hour, now: reading.checkedAt)
                XCTAssertEqual(retained.status, .unavailable)
                let window = retained.windows[0]
                let trend = try XCTUnwrap(window.usageTrend)
                let analysis = trend.analysis(window: window, reading: retained, now: reading.checkedAt)
                XCTAssertEqual(analysis.status, "stale")
                XCTAssertEqual(analysis.used, 1)
                XCTAssertNil(analysis.forecast)
            }
            reading.windows[0].resetsAt = base.addingTimeInterval(3600)
            history.record(reading, account: account, now: reading.checkedAt)
        }
        let points = try XCTUnwrap(history.series.values.first?.points)
        XCTAssertEqual(points.map(\.connect), [false, false, false, true, false])
        XCTAssertEqual(points.last?.remaining, 0)
    }

    func testWeekRetentionAndShortRangeForecastDoNotFabricatePoints() throws {
        var history = LocalQuotaHistory()
        for index in 0...5760 {
            let reading = sample(Double(index * 120), index > 5750 ? Double(5780 - index) : 75)
            history.record(reading, account: account, now: reading.checkedAt)
        }
        let final = sample(8 * 86400, 20)
        for range in QuotaHistoryRange.allCases {
            let visible = history.projecting(final, account: account, range: range, now: final.checkedAt)
            let window = visible.windows[0]
            let trend = try XCTUnwrap(window.usageTrend)
            XCTAssertEqual(trend.range, range)
            XCTAssertLessThanOrEqual(trend.balancePoints.count, QuotaUsageTrend.maximumBalancePoints)
            XCTAssertTrue(trend.balancePoints.allSatisfy { $0.at >= trend.from && $0.at <= trend.to &&
                $0.at.timeIntervalSince(base).truncatingRemainder(dividingBy: 120) == 0 })
            XCTAssertEqual(trend.balancePoints.last?.remaining, 20)
            XCTAssertNotNil(trend.analysis(window: window, reading: visible, now: final.checkedAt).forecast)
        }
        try LocalQuotaHistory.file.validate(history)
        history.prune(before: final.checkedAt.addingTimeInterval(1))
        XCTAssertTrue(history.series.isEmpty)
    }

    func testFullArchiveReclaimsExpiredSlotsBeforeAcceptingNewWindows() throws {
        var history = LocalQuotaHistory()
        for _ in 0..<LocalQuotaHistory.limit {
            var config = account
            config.id = UUID()
            XCTAssertTrue(history.record(sample(0, 80), account: config, now: base))
        }
        XCTAssertFalse(history.record(sample(0, 80), account: account, now: base))
        let recent = sample(604801, 65)
        XCTAssertTrue(history.record(recent, account: account, now: recent.checkedAt))
        XCTAssertEqual(history.series.count, 1)
        XCTAssertEqual(history.series.values.first?.owner, account.id)
    }

    @MainActor
    func testPausingAccountOrGlobalRecordingBreaksTheNextSegmentAndRemovalClearsOnlyThatAccount() throws {
        let suite = "QuotaHistoryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let client = ProviderClient(credentialKeychain: OAuthFakeKeychain())
        let store = AppStore(directory: directory, client: client, startTimers: false, defaults: defaults)
        defer { store.stop() }
        var other = account
        other.id = UUID()
        store.accounts = [account, other]
        store.now = base
        store.setLocalHistoryEnabled(true)
        store.setReading(sample(0, 80), for: account)
        store.setReading(sample(0, 65, owner: "beta"), for: other)
        store.accounts[0].enabled = false
        store.accounts[0].enabled = true
        store.now = base.addingTimeInterval(60)
        store.setReading(sample(60, 70), for: account)
        store.setLocalHistoryEnabled(false)
        XCTAssertNil(store.presentationReading(for: account)?.windows[0].usageTrend)
        store.setLocalHistoryEnabled(true)
        store.now = base.addingTimeInterval(120)
        store.setReading(sample(120, 60), for: account)
        let trend = try XCTUnwrap(store.presentationReading(for: account)?.windows[0].usageTrend)
        XCTAssertEqual(trend.balancePoints.map(\.connect), [false, false, false])
        XCTAssertNil(trend.totalUsed)
        XCTAssertNil(store.accountRegistry.remove(account))
        XCTAssertEqual(store.localHistory.series.values.map(\.owner), [other.id])
        guard case let .loaded(saved) = store.persistence.load(LocalQuotaHistory.file) else {
            return XCTFail("Archive must survive a partial account removal")
        }
        XCTAssertEqual(saved.series.values.map(\.owner), [other.id])
    }

    @MainActor
    func testProfileStorageOptInAndRestartNeverLeakRawIdentifiersOrSyncLocalHistory() throws {
        let suite = "QuotaHistoryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(directory: directory, startTimers: false, defaults: defaults)
        defer { store.stop() }
        let file = directory.appendingPathComponent(LocalQuotaHistory.file.name)
        let t = Date().addingTimeInterval(-80)
        var reading = sample(0, 70)
        reading.lastSuccessAt = t
        reading.checkedAt = t
        store.now = t
        store.accounts = [account]
        try store.storePersistence.save(store.accounts, name: "accounts.json")
        store.setReading(reading, for: account)
        store.flushLocalHistory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let records = try store.storeCloudSync.exportCloudRecords()
        store.setLocalHistoryEnabled(true)
        XCTAssertEqual(try store.storeCloudSync.exportCloudRecords(), records)
        let initial = try Data(contentsOf: file)
        for secret in [account.name, account.location, "first@example.test", try XCTUnwrap(reading.identityKey), "weekly"] {
            XCTAssertFalse(String(decoding: initial, as: UTF8.self).contains(secret))
        }
        store.now = t.addingTimeInterval(65)
        reading.lastSuccessAt = store.now
        reading.checkedAt = store.now
        reading.windows[0].remainingPercent = 62
        store.setReading(reading, for: account)
        store.flushLocalHistory(ifDue: true)
        XCTAssertEqual(try Data(contentsOf: file), initial)
        XCTAssertEqual(store.presentationReading(for: account)?.windows.first?.usageTrend?.totalUsed, 8)
        XCTAssertNil(store.readings[account.id]?.windows.first?.usageTrend)
        store.loadDemo()
        let saved = try Data(contentsOf: file)
        XCTAssertNotEqual(saved, initial)
        store.clearLocalHistory()
        store.setLocalHistoryEnabled(false)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        store.exitDemo()
        XCTAssertTrue(store.localHistoryEnabled)
        XCTAssertEqual(store.localHistory.series.values.first?.points.count, 2)
        let other = try XCTUnwrap(UserDefaults(suiteName: suite + ".other"))
        defer { other.removePersistentDomain(forName: suite + ".other") }
        store.reloadProfile(StoreProfile(directory: directory.appendingPathComponent("other"), defaults: other))
        XCTAssertFalse(store.localHistoryEnabled)
        XCTAssertTrue(store.localHistory.series.isEmpty)
        store.reloadProfile(StoreProfile(directory: directory, defaults: defaults))
        XCTAssertTrue(store.localHistoryEnabled)
        XCTAssertEqual(store.localHistory.series.values.first?.points.count, 2)
        store.clearLocalHistory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(store.localHistory.series.isEmpty)
    }

    @MainActor
    func testUnreadableArchiveRemainsProtected() throws {
        let suite = "QuotaHistoryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent(LocalQuotaHistory.file.name)
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: file)
        let store = AppStore(directory: directory, startTimers: false, defaults: defaults)
        defer { store.stop() }
        store.accounts = [account]
        store.setLocalHistoryEnabled(true)
        store.now = base
        store.setReading(sample(0, 70), for: account)
        store.clearLocalHistory()
        store.flushLocalHistory()
        XCTAssertTrue(store.localHistoryBlocked)
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }
}
