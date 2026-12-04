import Foundation
import XCTest
@testable import TokenBar

final class ClientRefreshStateTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_792_022_400)

    func testWaitingKeepsLastVerifiedQuotaAndMetadataVisibleAsStale() {
        let previous = verifiedReading(identity: AccountIdentity.locationKey(provider: "codex", location: "/tmp/synthetic-auth.json"))
        let checkedAt = base.addingTimeInterval(30)
        let waiting = failure(at: checkedAt).retainingClientRefreshReading(previous)
        XCTAssertEqual(waiting.status, .awaitingClientRefresh)
        XCTAssertEqual(waiting.checkedAt, checkedAt)
        XCTAssertEqual(waiting.lastSuccessAt, previous.lastSuccessAt)
        XCTAssertEqual(waiting.windows, previous.windows)
        XCTAssertEqual(waiting.credits, previous.credits)
        XCTAssertEqual(waiting.resetCardsAvailable, previous.resetCardsAvailable)
        XCTAssertEqual(waiting.email, previous.email)
        XCTAssertEqual(waiting.planName, previous.planName)
        XCTAssertEqual(waiting.identityKey, previous.identityKey)
        XCTAssertEqual(waiting.resetHistoryIdentity, previous.resetHistoryIdentity)
        XCTAssertEqual(waiting.sourceCollectedAt, previous.sourceCollectedAt)
        XCTAssertEqual(waiting.awaitingClientRefreshSince, checkedAt)
        XCTAssertEqual(waiting.detail, "凭据已过期，等待官方客户端续期。")
        XCTAssertEqual(waiting.reason, "awaiting_client_refresh")
        XCTAssertTrue(waiting.hasVisibleQuota)
        XCTAssertFalse(waiting.isFresh(at: checkedAt))
        XCTAssertEqual(waiting.displayStatus(at: checkedAt), .awaitingClientRefresh)
    }

    func testWaitingStartPersistsAcrossRestartAndEscalatesExactlyAfterOneDay() throws {
        let first = failure(at: base).retainingClientRefreshReading(nil)
        XCTAssertNil(first.lastSuccessAt)
        XCTAssertTrue(first.windows.isEmpty)
        XCTAssertEqual(first.awaitingClientRefreshSince, base)
        let restored = try JSONDecoder().decode(AccountReading.self, from: JSONEncoder().encode(first))
        XCTAssertEqual(restored, first)
        let before = failure(at: base.addingTimeInterval(86_399)).retainingClientRefreshReading(restored)
        XCTAssertEqual(before.status, .awaitingClientRefresh)
        XCTAssertEqual(before.awaitingClientRefreshSince, base)
        let boundary = failure(at: base.addingTimeInterval(86_400)).retainingClientRefreshReading(before)
        XCTAssertEqual(boundary.status, .needsAuth)
        XCTAssertEqual(boundary.awaitingClientRefreshSince, base)
        XCTAssertEqual(boundary.reason, "needs_auth")
        XCTAssertEqual(boundary.detail, ProviderError.needsAuth.message)
        let later = failure(at: base.addingTimeInterval(90_000)).retainingClientRefreshReading(boundary)
        XCTAssertEqual(later.status, .needsAuth)
        XCTAssertEqual(later.awaitingClientRefreshSince, base)
    }

    func testSuccessfulOrExplicitAuthenticationReadingDoesNotInheritWaitingState() {
        let previous = failure(at: base).retainingClientRefreshReading(nil)
        let recovered = verifiedReading(identity: "synthetic-identity")
        XCTAssertEqual(recovered.retainingClientRefreshReading(previous), recovered)
        var invalidGrant = failure(at: base.addingTimeInterval(1))
        invalidGrant.status = .needsAuth
        XCTAssertEqual(invalidGrant.retainingClientRefreshReading(previous), invalidGrant)
        XCTAssertNil(recovered.awaitingClientRefreshSince)
    }

    func testReminderAuthenticationEventWaitsForOneDayEscalation() throws {
        let account = config(provider: .codex)
        let initial = verifiedReading(identity: AccountIdentity.locationKey(provider: "codex", location: account.location))
        var state = QuotaInsightState()
        let preferences = QuotaInsightPreferences()
        state.update(accounts: [account], readings: [account.id: initial], preferences: preferences, now: base)
        let since = base.addingTimeInterval(10)
        let waiting = failure(at: since).retainingClientRefreshReading(initial)
        state.update(accounts: [account], readings: [account.id: waiting], preferences: preferences, now: since)
        let before = failure(at: since.addingTimeInterval(86_399)).retainingClientRefreshReading(waiting)
        state.update(accounts: [account], readings: [account.id: before], preferences: preferences, now: before.checkedAt)
        XCTAssertTrue(state.events.filter { $0.kind == .authentication }.isEmpty)
        let escalated = failure(at: since.addingTimeInterval(86_400)).retainingClientRefreshReading(before)
        state.update(accounts: [account], readings: [account.id: escalated], preferences: preferences, now: escalated.checkedAt)
        let authentication = try XCTUnwrap(state.events.first { $0.kind == .authentication })
        XCTAssertEqual(state.events.filter { $0.kind == .authentication }.count, 1)
        XCTAssertTrue(state.isActionable(authentication, account: account, reading: escalated, preferences: preferences, now: escalated.checkedAt))
        XCTAssertFalse(state.isActionable(authentication, account: account, reading: before, preferences: preferences, now: before.checkedAt))
        try state.validate()
    }

    func testAmbiguousLegacyIdentityIsQuarantinedInsteadOfMigratingByAccountUUID() throws {
        for provider in [ProviderKind.codex, .claude, .grok] {
            let account = config(provider: provider)
            let legacy = String(repeating: "a", count: 64)
            let location = AccountIdentity.locationKey(provider: provider.rawValue, location: account.location)
            var old = verifiedReading(identity: legacy)
            old.windows[0].resetsAt = base.addingTimeInterval(-60)
            old.lastSuccessAt = base.addingTimeInterval(-120)
            old.sourceCollectedAt = old.lastSuccessAt
            var history = ResetCalendarHistory()
            history.incorporate(account: account, previous: nil, next: old, at: base)
            let original = try XCTUnwrap(history.accounts[account.id]?.archived.first)
            let next = verifiedReading(identity: location, at: base.addingTimeInterval(1))
            history.incorporate(account: account, previous: old, next: next, at: next.checkedAt)
            XCTAssertEqual(Set(history.accounts.keys), [account.id])
            XCTAssertEqual(history.accounts[account.id]?.identityKey, location)
            XCTAssertTrue(history.accounts[account.id]?.archived.isEmpty == true)
            XCTAssertEqual(history.accounts[account.id]?.quarantined?.first?.archived, [original])
            XCTAssertEqual(history.records(for: account, reading: next).count, 1)
            let restored = try JSONDecoder().decode(ResetCalendarHistory.self, from: JSONEncoder().encode(history))
            XCTAssertEqual(restored.records(for: account, reading: next), history.records(for: account, reading: next))
            let remembered = RememberedAccountEmail(email: "synthetic@example.invalid", sourceSignature: AccountEmail.sourceSignature(account), identityKey: legacy)
            XCTAssertTrue(remembered.conflicts(with: next))
            var anotherUUID = account
            anotherUUID.id = UUID()
            XCTAssertTrue(history.records(for: anotherUUID, reading: next).isEmpty)
        }
    }

    func testDifferentLocationIdentityCannotInheritMigratedHistoryOrEmail() {
        let account = config(provider: .codex)
        let currentIdentity = AccountIdentity.locationKey(provider: "codex", location: account.location)
        let otherIdentity = AccountIdentity.locationKey(provider: "codex", location: "/tmp/synthetic-other-auth.json")
        var old = verifiedReading(identity: currentIdentity)
        old.windows[0].resetsAt = base.addingTimeInterval(-60)
        var history = ResetCalendarHistory()
        history.incorporate(account: account, previous: nil, next: old, at: base)
        let next = verifiedReading(identity: otherIdentity, at: base.addingTimeInterval(1))
        XCTAssertTrue(AccountIdentity.conflicts(currentIdentity, otherIdentity))
        XCTAssertTrue(history.records(for: account, reading: next).isEmpty)
        let remembered = RememberedAccountEmail(email: "synthetic@example.invalid", sourceSignature: AccountEmail.sourceSignature(account), identityKey: currentIdentity)
        XCTAssertTrue(remembered.conflicts(with: next))
        history.incorporate(account: account, previous: old, next: next, at: next.checkedAt)
        XCTAssertTrue(history.accounts[account.id]?.archived.isEmpty == true)
        XCTAssertEqual(history.accounts[account.id]?.identityKey, otherIdentity)
        var changedSource = account
        changedSource.location = "/tmp/synthetic-other-auth.json"
        XCTAssertNotEqual(AccountEmail.sourceSignature(account), AccountEmail.sourceSignature(changedSource))
        XCTAssertTrue(history.records(for: changedSource, reading: next).isEmpty)
    }

    private func config(provider: ProviderKind) -> AccountConfig {
        AccountConfig(provider: provider, name: "Synthetic Account", method: provider == .grok ? .grokCLI : .localFile, location: "/tmp/synthetic-auth.json")
    }

    private func verifiedReading(identity: String, at observed: Date? = nil) -> AccountReading {
        let observed = observed ?? base
        return AccountReading(status: .connected, checkedAt: observed, lastSuccessAt: observed,
            windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 73, resetsAt: base.addingTimeInterval(7 * 86_400), startsAt: base)],
            credits: 12, resetCardsAvailable: 0, email: "synthetic@example.invalid", identityKey: identity,
            planName: "Synthetic Plan", sourceCollectedAt: observed)
    }

    private func failure(at checkedAt: Date) -> AccountReading {
        AccountReading(status: .awaitingClientRefresh, checkedAt: checkedAt, lastSuccessAt: nil)
    }
}
