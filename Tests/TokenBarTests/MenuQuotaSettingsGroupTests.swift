import XCTest
@testable import TokenBar

final class MenuQuotaSettingsGroupTests: XCTestCase {
    private func account(_ name: String, enabled: Bool = true) -> AccountConfig {
        AccountConfig(provider: .snapshot, name: name, method: .snapshotFile,
                      location: "/synthetic.json", enabled: enabled)
    }

    private func metric(_ account: AccountConfig, _ window: String) -> MenuQuotaMetric {
        MenuQuotaMetric(accountID: account.id, windowID: window, accountName: account.name,
                        windowLabel: window, group: "default")
    }

    func testGroupsPreserveAccountAndMetricOrderAndOmitEmptyOrDisabledAccounts() {
        let first = account("first"), empty = account("empty"), second = account("second")
        let disabled = account("disabled", enabled: false), unknown = account("unknown")
        let metrics = [metric(second, "weekly"), metric(first, "five-hour"),
                       metric(disabled, "weekly"), metric(first, "weekly"), metric(unknown, "weekly")]
        let groups = MenuQuotaSettingsGroup.groups(accounts: [first, empty, disabled, second], metrics: metrics)

        XCTAssertEqual(groups.map(\.id), [first.id, second.id])
        XCTAssertEqual(groups.map(\.account), [first, second])
        XCTAssertEqual(groups.map(\.metrics), [[metrics[1], metrics[3]], [metrics[0]]])
        XCTAssertTrue(MenuQuotaSettingsGroup.groups(accounts: [first], metrics: [MenuQuotaMetric]()).isEmpty)
        XCTAssertTrue(MenuQuotaSettingsGroup.groups(accounts: [], metrics: metrics).isEmpty)
    }

    func testMetricsAreTraversedOnceAcrossMultipleAccounts() {
        let accounts = (0..<12).map { account("account-\($0)") }
        let metrics = CountedMetrics(accounts.flatMap { [metric($0, "weekly"), metric($0, "five-hour")] })

        let groups = MenuQuotaSettingsGroup.groups(accounts: accounts, metrics: metrics)

        XCTAssertEqual(groups.count, accounts.count)
        XCTAssertEqual(groups.flatMap(\.metrics), metrics.values)
        XCTAssertEqual(metrics.traversals, 1, "Grouping must scan the full metric list only once, regardless of account count.")
    }

    private final class CountedMetrics: Sequence {
        let values: [MenuQuotaMetric]
        private(set) var traversals = 0

        init(_ values: [MenuQuotaMetric]) { self.values = values }

        func makeIterator() -> IndexingIterator<[MenuQuotaMetric]> {
            traversals += 1
            return values.makeIterator()
        }
    }
}
