import Foundation
import XCTest
@testable import TokenBar

final class QuotaAnalysisEmailGroupingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_155_200)

    func testSharedEmailKeepsProvidersIdentitiesWindowsAndBalancesSeparate() throws {
        let codex = try row(provider: .codex, email: " Person@Example.test ", remaining: 80)
        let claude = try row(provider: .claude, email: "person@example.test", remaining: 25)
        let anotherWindow = try row(provider: .codex, email: "PERSON@example.test", remaining: 60,
                                    account: codex.account, windowID: "session")
        let input = [codex, claude, anotherWindow]
        let group = try XCTUnwrap(QuotaAnalysisEmailGroup.make(rows: input).first)
        XCTAssertEqual(QuotaAnalysisEmailGroup.make(rows: input).count, 1)
        XCTAssertEqual(group.title, "person@example.test")
        XCTAssertEqual(group.rows.map(\.id), input.map(\.id))
        XCTAssertEqual(group.rows.map(\.reading.identityKey), input.map(\.reading.identityKey))
        XCTAssertEqual(group.rows.map(\.window.remainingPercent), [80, 25, 60])
        XCTAssertEqual(group.rows.map(\.product), ["codex", "claude", "codex"])
        XCTAssertFalse(group.rows[0].isComparable(to: group.rows[1]))
        XCTAssertFalse(group.rows[0].isComparable(to: group.rows[2]))
        let csv = QuotaRecapCSV.make(rows: group.rows, range: .hour, now: now)
        XCTAssertEqual(csv, QuotaRecapCSV.make(rows: input, range: .hour, now: now))
        XCTAssertEqual(csv.components(separatedBy: "\r\n").count, 5, "Keep one CSV row per account/window plus the header and trailing newline.")
    }

    func testUnknownAndInvalidEmailsFormOneLastGroupWithoutUsingDisplayLabels() throws {
        let unknown = try row(provider: .codex, email: nil)
        let second = try row(provider: .claude, email: "second@example.test")
        let invalid = try row(provider: .claude, email: "invalid email")
        let first = try row(provider: .codex, email: "first@example.test")
        let control = try row(provider: .codex, email: "fake@example.test\n")
        let groups = QuotaAnalysisEmailGroup.make(rows: [unknown, second, invalid, first, control])
        XCTAssertEqual(groups.map(\.title), ["second@example.test", "first@example.test", "邮箱待确认"])
        XCTAssertEqual(groups.last?.rows.map(\.id), [unknown.id, invalid.id, control.id])
        XCTAssertEqual(groups.flatMap(\.rows).count, 5)
        XCTAssertTrue(QuotaAnalysisEmailGroup.make(rows: []).isEmpty)
    }

    func testEmailGroupingDoesNotChangeComparisonOrSelection() throws {
        let first = try row(provider: .codex, email: "shared@example.test")
        let second = try row(provider: .codex, email: "shared@example.test")
        XCTAssertTrue(first.isComparable(to: second), "Sharing an email must not merge two separately verified accounts.")
        var duplicateReading = second.reading
        duplicateReading.identityKey = first.reading.identityKey
        let duplicate = try XCTUnwrap(QuotaAnalysisRow(account: second.account, reading: duplicateReading,
            window: second.window, accountLabel: second.accountLabel, product: second.product,
            verifiedEmail: second.verifiedEmail))
        let grouped = QuotaAnalysisEmailGroup.make(rows: [first, second, duplicate]).flatMap(\.rows)
        XCTAssertEqual(grouped.count, 3, "Grouping must not deduplicate identities.")
        XCTAssertFalse(grouped[0].isComparable(to: grouped[2]), "Existing duplicate-identity comparison protection stays active.")
        let selection = QuotaAnalysisSelection(accountID: second.account.id.uuidString,
            windowKey: second.semantics.selectionKey, comparisonID: first.account.id.uuidString)
        XCTAssertEqual(selection.selected(in: grouped)?.id, second.id)
    }

    private func row(provider: ProviderKind, email: String?, remaining: Double = 50,
                     account: AccountConfig? = nil, windowID: String = "weekly") throws -> QuotaAnalysisRow {
        let account = account ?? AccountConfig(provider: provider, name: "User editable name",
            method: .localFile, location: "/unused-synthetic.json")
        let window = QuotaWindow(id: windowID, label: windowID, remainingPercent: remaining)
        let reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
            windows: [window], identityKey: AccountIdentity.verifiedKey(provider: provider.rawValue, accountID: account.id.uuidString))
        return try XCTUnwrap(QuotaAnalysisRow(account: account, reading: reading, window: window,
            accountLabel: "not-the-verified-email@example.test", product: provider.rawValue, verifiedEmail: email))
    }
}
