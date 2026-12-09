import Foundation
import XCTest
@testable import TokenBar

final class SnapshotTrendParsingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_145_600)

    private func row(_ id: String, point: Any = "2026-10-27T23:59:59Z") -> [String: Any] {
        let trend: [String: Any] = ["metric": "quota", "unit": "percentage-points", "status": "ready",
            "from": "2026-10-27T23:00:00Z", "to": "2026-10-28T00:00:00Z", "bucketSeconds": 300,
            "coverageSeconds": 300, "observedAt": "2026-10-28T00:00:00Z",
            "balancePoints": [["at": point, "remaining": 50, "connect": false]]]
        return ["id": id, "status": "connected", "lastSuccessAt": "2026-10-28T00:00:00Z",
            "windows": [["id": "week", "remainingPercent": 50, "usageTrend": trend]]]
    }

    func testFoundationTrendParsingMatchesIndependentRowsIncludingMalformedHistory() throws {
        let rows = [row("one"), row("two"), row("invalid", point: "2026-02-29T00:00:00Z"),
                    row("numeric", point: 1_793_145_599), row("offset", point: "2026-10-28T07:59:59+08:00")]
        let data = try JSONSerialization.data(withJSONObject: ["accounts": rows])
        let catalog = try SnapshotCatalog.parse(data, source: "synthetic", at: now)
        for (entry, raw) in zip(catalog.entries, rows) {
            var expected = try ProviderClient.parseSnapshotRow(raw, collectedAt: nil, hasCollectedAt: false,
                sourceAccountID: entry.id, source: "synthetic", at: now)
            expected.displayOrder = entry.reading.displayOrder
            XCTAssertEqual(entry.reading, expected)
        }
        XCTAssertNotNil(catalog.entries[0].reading.windows[0].usageTrend)
        XCTAssertEqual(catalog.entries[0].reading.windows[0].usageTrend, catalog.entries[1].reading.windows[0].usageTrend)
        XCTAssertNil(catalog.entries[2].reading.windows[0].usageTrend)
        XCTAssertNil(catalog.entries[3].reading.windows[0].usageTrend)
        XCTAssertEqual(catalog.entries[0].reading.windows[0].usageTrend, catalog.entries[4].reading.windows[0].usageTrend)
    }

    func testFoundationTrendParsingPreservesChangedBalancesAcrossDocuments() throws {
        let first = try SnapshotCatalog.parse(object: ["accounts": [row("one")]], source: "synthetic", at: now)
        var changed = row("one")
        var windows = changed["windows"] as! [[String: Any]]
        var trend = windows[0]["usageTrend"] as! [String: Any]
        trend["balancePoints"] = [["at": "2026-10-27T23:59:59Z", "remaining": 20, "connect": false]]
        windows[0]["usageTrend"] = trend
        windows[0]["remainingPercent"] = 20
        changed["windows"] = windows
        let second = try SnapshotCatalog.parse(object: ["accounts": [changed]], source: "synthetic", at: now)
        XCTAssertEqual(first.entries[0].reading.windows[0].usageTrend?.balancePoints[0].remaining, 50)
        XCTAssertEqual(second.entries[0].reading.windows[0].usageTrend?.balancePoints[0].remaining, 20)
        XCTAssertEqual(second.entries[0].reading.windows[0].remainingPercent, 20)
    }
}
