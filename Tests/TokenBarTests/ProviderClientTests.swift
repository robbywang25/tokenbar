import XCTest
@testable import TokenBar

final class ProviderClientTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_791_504_000)

    func testHTTPRateLimitAndServerRetryAfterReachProviderErrors() async throws {
        defer { QuotaURLProtocol.handler = nil }
        for status in [429, 503] {
            QuotaURLProtocol.handler = { request, client, proto in
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "37"])!
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(proto)
            }
            do {
                _ = try await mockClient().get("https://fixture.example.test/quota", headers: [:])
                XCTFail("A retryable HTTP response must fail the fetch.")
            } catch { XCTAssertEqual(error as? ProviderError, .rateLimited(retryAfter: 37)) }
        }
    }

    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    func testCodexKeepsDefaultReserveReviewAndCreditsSeparate() throws {
        let data = try json([
            "rate_limit": ["primary_window": ["used_percent": 0, "limit_window_seconds": 18_000, "reset_at": now.timeIntervalSince1970 + 3_600]],
            "additional_rate_limits": [["limit_name": "gpt-reserve", "normal_model_slug": "example-model", "rate_limit": ["secondary_window": ["used_percent": 100, "limit_window_seconds": 604_800]]]],
            "code_review_rate_limit": ["primary_window": ["used_percent": 25]],
            "credits": ["balance": "42.5", "unlimited": false],
            "rate_limit_reset_credits": ["available": 2, "cards": [["status": "available", "expires_at": now.timeIntervalSince1970 + 86_400]]]
        ])
        let reading = try ProviderClient.parseCodex(data, at: now)
        XCTAssertEqual(reading.windows.map(\.remainingPercent), [100, 0, 75])
        XCTAssertEqual(reading.windows.map(\.group), ["default", "reserve", "code-review"])
        XCTAssertEqual(reading.windows[1].model, "example-model")
        XCTAssertEqual(reading.windows[0].label, "5 小时")
        XCTAssertEqual(reading.windows[0].startsAt, now.addingTimeInterval(3_600 - 18_000))
        XCTAssertEqual(reading.credits, 42.5)
        XCTAssertEqual(reading.resetCardsAvailable, 2)
        XCTAssertEqual(reading.resetCards[0].expiresAt, now.addingTimeInterval(86_400))
    }

    func testProviderPercentagesRejectOutOfRangeAndBooleans() throws {
        for invalid: Any in [-0.1, 100.1, true, "25"] {
            let data = try json(["rate_limit": ["primary_window": ["used_percent": invalid]]])
            XCTAssertThrowsError(try ProviderClient.parseCodex(data, at: now)) { XCTAssertEqual($0 as? ProviderError, .invalidData) }
        }
    }

    func testCodexPointsRequireEveryEnablingPermissionRegardlessOfBalance() throws {
        func stage(_ credits: [String: Any], spendReached: Any, ordinary: Any = false) throws -> CodexUsageStage? {
            let raw: [String: Any] = [
                "rate_limit": ["allowed": ordinary, "primary_window": ["used_percent": 100]],
                "credits": credits.merging(["balance": "42"]) { value, _ in value },
                "spend_control": ["reached": spendReached],
                "additional_rate_limits": [
                    ["limit_name": "other", "rate_limit": ["allowed": false]],
                    ["limit_name": "gpt-reserve", "rate_limit": ["allowed": true]]
                ]
            ]
            return try ProviderClient.parseCodex(json(raw), at: now).codexUsageStage
        }
        let open = ["has_credits": true, "overage_limit_reached": false]
        XCTAssertEqual(try stage(open, spendReached: false), .points)
        XCTAssertEqual(try stage(open, spendReached: false, ordinary: true), .plan)
        XCTAssertEqual(try stage(open, spendReached: false, ordinary: 0), .unconfirmed)
        XCTAssertEqual(try stage(open, spendReached: 0), .unconfirmed)
        XCTAssertEqual(try stage(["has_credits": true], spendReached: false), .unconfirmed)
        XCTAssertEqual(try stage(["overage_limit_reached": false], spendReached: false), .unconfirmed)
        XCTAssertEqual(try stage(open, spendReached: true), .reserve)
        XCTAssertEqual(try stage(["has_credits": false], spendReached: NSNull()), .reserve)
        XCTAssertEqual(try stage(["overage_limit_reached": true], spendReached: NSNull()), .reserve)
    }

    func testSnapshotPermissionPriorityAndAccountTimestamp() throws {
        var row: [String: Any] = ["id": "fixture", "product": "codex", "status": "connected",
            "sourceCollectedAt": now.timeIntervalSince1970, "lastSuccessAt": now.timeIntervalSince1970,
            "windows": [["remainingPercent": 0]], "credits": ["remaining": 42]]
        func parse(_ row: [String: Any]) throws -> AccountReading {
            try ProviderClient.parseSnapshot(json(["collectedAt": now.timeIntervalSince1970, "accounts": [row]]),
                sourceAccountID: "fixture", at: now)
        }
        for ordinary in [true, false, nil] as [Bool?] {
            for points in [true, false, nil] as [Bool?] {
                for reserve in [true, false, nil] as [Bool?] {
                    row["usageRoute"] = ["defaultAllowed": ordinary, "pointsAllowed": points, "reserveAllowed": reserve].compactMapValues { $0 }
                    let expected: CodexUsageStage
                    switch (ordinary, points, reserve) {
                    case (true, _, _): expected = .plan
                    case (false, true, _): expected = .points
                    case (false, false, true): expected = .reserve
                    case (false, false, false): expected = .exhausted
                    default: expected = .unconfirmed
                    }
                    XCTAssertEqual(try parse(row).codexUsageStage, expected)
                }
            }
        }
        row["usageRoute"] = ["defaultAllowed": true]
        row.removeValue(forKey: "sourceCollectedAt")
        XCTAssertEqual(try parse(row).codexUsageStage, .unconfirmed)
        row["sourceCollectedAt"] = now.timeIntervalSince1970
        row["product"] = "claude"
        XCTAssertNil(try parse(row).codexUsageStage)
        row["product"] = "codex"
        row["status"] = "stale"
        XCTAssertNil(try parse(row).codexUsageStage)
    }

    func testClaudeModelWindowsAndResetTimes() throws {
        let data = try json([
            "five_hour": ["utilization": 16.5, "resets_at": "2026-10-09T12:00:00.000Z"],
            "seven_day_opus": ["utilization": 75],
            "seven_day_sonnet": NSNull()
        ])
        let reading = try ProviderClient.parseClaude(data, at: now)
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.windows[0].remainingPercent, 83.5)
        XCTAssertEqual(reading.windows[1].label, "Opus 每周")
        XCTAssertEqual(reading.windows[0].resetsAt?.timeIntervalSince(reading.windows[0].startsAt!), 18_000)
    }

    func testGrokBillingUsesProviderPeriod() throws {
        let data = try json(["config": ["creditUsagePercent": 62, "currentPeriod": ["type": "USAGE_PERIOD_TYPE_WEEKLY", "start": "2026-10-08T12:00:00Z", "end": "2026-10-15T12:00:00Z"]]])
        let reading = try ProviderClient.parseGrok(data, at: now)
        XCTAssertEqual(reading.windows[0].remainingPercent, 38)
        XCTAssertEqual(reading.windows[0].label, "每周")
        XCTAssertEqual(reading.windows[0].resetsAt?.timeIntervalSince(reading.windows[0].startsAt!), 604_800)
    }

    func testGrokAccountUsageReadsPlanWindow() throws {
        let reset = Date(timeIntervalSince1970: 1_797_001_658.742)
        let data = try json(["kind": "planUsage", "plan": "Ultra", "period": "weekly", "usedPercent": 17.934831663507538, "resetsAtMs": 1_797_001_658_742, "onDemand": ["mode": "unlimited", "usedCents": 0], "partialFailure": NSNull()])
        let reading = try ProviderClient.parseGrok(data, at: now)
        XCTAssertEqual(reading.status, .connected)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].id, "weekly")
        XCTAssertEqual(reading.windows[0].label, "每周")
        XCTAssertEqual(reading.windows[0].remainingPercent!, 82.065168336492462, accuracy: 1e-9)
        XCTAssertEqual(reading.windows[0].resetsAt!.timeIntervalSince1970, reset.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(reading.windows[0].resetsAt?.timeIntervalSince(reading.windows[0].startsAt!), 604_800)

        XCTAssertEqual(reading.planName, "Ultra")

        let monthly = try ProviderClient.parseGrok(try json(["kind": "planUsage", "period": "monthly", "usedPercent": 40, "resetsAtMs": 1_799_000_000_000]), at: now)
        XCTAssertEqual(monthly.windows[0].label, "每月")
        XCTAssertEqual(monthly.windows[0].remainingPercent, 60)
        XCTAssertNotNil(monthly.windows[0].resetsAt)
        XCTAssertNil(monthly.windows[0].startsAt, "A monthly reset alone does not establish the cycle start.")

        let legacy = try ProviderClient.parseGrok(try json(["config": ["creditUsagePercent": 17, "currentPeriod": ["type": "USAGE_PERIOD_TYPE_WEEKLY", "start": "2026-12-04T15:07:38.742+00:00", "end": "2026-12-11T15:07:38.742+00:00"]], "subscription_tier": "SuperGrok Heavy"]), at: now)
        XCTAssertEqual(legacy.windows[0].id, reading.windows[0].id, "1.x and 2.x name the weekly window identically, so saved menu selections survive the CLI upgrade.")
        XCTAssertEqual(legacy.planName, "SuperGrok Heavy")
    }

    func testGrokAccountUsageWithoutPersonalPlanIsNotAQuota() throws {
        for kind in ["managedByTeam", "apiKey", "modelEndpoint", "noBillingData"] {
            XCTAssertThrowsError(try ProviderClient.parseGrok(try json(["kind": kind]), at: now)) { XCTAssertEqual($0 as? ProviderError, .unsupported, kind) }
        }
        // The refresh path turns this error into a reading that blocks the
        // cached personal-plan value from reappearing in the menu bar.
        let blocked = AccountReading(status: ProviderError.unsupported.readingStatus, checkedAt: now, lastSuccessAt: nil, detail: ProviderError.unsupported.message)
        XCTAssertEqual(blocked.status, .unsupported)
        XCTAssertTrue(MenuReadingCache.blocksFallback(blocked))
        XCTAssertThrowsError(try ProviderClient.parseGrok(try json(["kind": "planUsage", "period": "weekly", "usedPercent": 140, "resetsAtMs": 1_797_001_658_742]), at: now))
    }

    func testGrokACPReadsAccountUsageFromCurrentCLI() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-acp-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("fixture-cli")
        let trace = directory.appendingPathComponent("trace.jsonl")
        // Local fake of Grok CLI 2.x; it never reads a credential or reaches a network.
        let script = """
        #!/bin/sh
        IFS= read -r first
        printf '%s\\n' "$first" > '\(trace.path)'
        printf '%s\\n' '{"jsonrpc":"2.0","method":"_x.ai/settings/update","params":{"dock_enabled":true}}'
        printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        IFS= read -r second
        printf '%s\\n' "$second" >> '\(trace.path)'
        printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"kind":"planUsage","plan":"Ultra","period":"weekly","usedPercent":25,"resetsAtMs":1797001658742,"onDemand":{"mode":"unlimited","usedCents":0},"partialFailure":null}}'
        while IFS= read -r ignored; do :; done
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = AccountConfig(provider: .grok, name: "Fixture", method: .grokCLI, location: executable.path)
        let reading = try await mockClient().fetch(config)
        XCTAssertEqual(reading.windows.first?.remainingPercent, 75)
        XCTAssertEqual(reading.windows.first?.label, "每周")
        XCTAssertEqual(reading.identityKey, "grok:default-login")
        let messages = try String(contentsOf: trace).split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(messages.map { $0["method"] as? String }, ["initialize", "_x.ai/account/usage"], "A CLI that knows the usage method is never asked for legacy billing.")
    }

    func testSnapshotNeverFreshensOldSourceTimestamp() throws {
        let old = now.addingTimeInterval(-3_600)
        let data = try snapshot(observed: old)
        let reading = try ProviderClient.parseSnapshot(data, at: now)
        XCTAssertEqual(reading.status, .stale)
        XCTAssertEqual(reading.lastSuccessAt, old)
        XCTAssertEqual(reading.checkedAt, old)
        XCTAssertEqual(reading.windows.first?.remainingPercent, 40)
    }

    func testSnapshotRespectsPerSourceCollectionTimeIncludingExplicitNullAndInvalidValues() throws {
        let base: [String: Any] = ["id": "fixture", "status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                                   "windows": [["id": "weekly", "remainingPercent": 40]]]
        for raw: Any in [NSNull(), "not-a-date", true, now.addingTimeInterval(-121).timeIntervalSince1970, now.addingTimeInterval(61).timeIntervalSince1970] {
            var account = base
            account["sourceCollectedAt"] = raw
            let data = try json(["collectedAt": now.timeIntervalSince1970, "accounts": [account]])
            let reading = try ProviderClient.parseSnapshot(data, at: now)
            XCTAssertEqual(reading.sourceCollectedAtPresent, true)
            XCTAssertEqual(reading.status, .stale)
            XCTAssertFalse(reading.isFresh(at: now))
            XCTAssertEqual(reading.lastSuccessAt, now)
        }
        var independent = base
        independent["sourceCollectedAt"] = now.timeIntervalSince1970
        let staleEnvelope = try json(["collectedAt": now.addingTimeInterval(-600).timeIntervalSince1970, "accounts": [independent]])
        XCTAssertEqual(try ProviderClient.parseSnapshot(staleEnvelope, at: now).status, .connected)
        let inheritedStale = try json(["collectedAt": now.addingTimeInterval(-600).timeIntervalSince1970, "accounts": [base]])
        XCTAssertEqual(try ProviderClient.parseSnapshot(inheritedStale, at: now).status, .stale)
        let legacy = try ProviderClient.parseSnapshot(json(base), at: now)
        XCTAssertEqual(legacy.status, .connected)
        XCTAssertNil(legacy.sourceCollectedAtPresent)
    }

    func testSnapshotKeepsSafePlanNameAndDiscardsBillingAndUnsafePlanFields() throws {
        var object: [String: Any] = ["id": "fixture", "status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                                      "windows": [["remainingPercent": 40]],
                                      "subscription": ["planName": "Claude Max", "monthlyPrice": 999_999, "currency": "private-currency", "paymentHistory": "private-history"]]
        let reading = try ProviderClient.parseSnapshot(json(object), at: now)
        XCTAssertEqual(reading.planName, "Claude Max")
        let encoded = String(data: try JSONEncoder().encode(reading), encoding: .utf8)!
        XCTAssertFalse(encoded.contains("monthlyPrice"))
        XCTAssertFalse(encoded.contains("private-currency"))
        XCTAssertFalse(encoded.contains("private-history"))
        for invalid in ["Bearer credential", "sk-fixture", "eyJfixture", "Plan\nOther", String(repeating: "A", count: 65), "   "] {
            object["subscription"] = ["planName": invalid]
            XCTAssertNil(try ProviderClient.parseSnapshot(json(object), at: now).planName)
        }
    }

    func testSnapshotReadsOnlySupportedNumericPlanMultipliersAndPreservesRawPlan() throws {
        var object: [String: Any] = ["id": "fixture", "status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                                      "windows": [["remainingPercent": 40]]]
        for multiplier in [5, 10, 20, 25, 50] {
            object["subscription"] = ["planName": "ChatGPT Pro 200", "planMultiplier": multiplier]
            let reading = try ProviderClient.parseSnapshot(json(object), at: now)
            XCTAssertEqual(reading.planName, "ChatGPT Pro 200")
            XCTAssertEqual(reading.planMultiplier, multiplier)
            let cached = try JSONDecoder().decode(AccountReading.self, from: JSONEncoder().encode(reading))
            XCTAssertEqual(cached.planMultiplier, multiplier)
        }
        for invalid: Any in ["20", true, false, NSNull(), -20, 0, 20.5, 200, 500, 1e20] {
            object["subscription"] = ["planName": "ChatGPT Pro 200", "planMultiplier": invalid]
            let reading = try ProviderClient.parseSnapshot(json(object), at: now)
            XCTAssertNil(reading.planMultiplier)
            XCTAssertEqual(reading.status, .connected)
        }
        object["subscription"] = ["planName": "Bearer credential", "planMultiplier": 20]
        let unsafePlan = try ProviderClient.parseSnapshot(json(object), at: now)
        XCTAssertNil(unsafePlan.planName)
        XCTAssertNil(unsafePlan.planMultiplier)
        object["subscription"] = ["planName": "ChatGPT Pro 200", "monthlyPrice": 200]
        XCTAssertNil(try ProviderClient.parseSnapshot(json(object), at: now).planMultiplier)
    }

    func testSnapshotPreservesKnownFailureReasonsWithoutEchoingUpstreamDetails() throws {
        let messages = ["rate_limited": "平台暂时限流，等待重试。", "reset_passed": "已到平台提供的刷新时间，等待新读数确认。",
                        "invalid_data": ProviderError.invalidData.message, "network_error": "额度来源暂时无法连接，显示上次成功读数。"]
        for (reason, expected) in messages {
            let data = try json(["id": "fixture", "status": "stale", "reason": reason, "lastSuccessAt": now.addingTimeInterval(-600).timeIntervalSince1970,
                                 "retryAt": now.addingTimeInterval(90).timeIntervalSince1970, "detail": "untrusted private response body", "windows": [["remainingPercent": 40]]])
            let reading = try ProviderClient.parseSnapshot(data, at: now)
            XCTAssertEqual(reading.status, .stale)
            XCTAssertEqual(reading.reason, reason)
            XCTAssertEqual(reading.detail, expected)
            XCTAssertFalse(reading.detail.contains("untrusted"))
            XCTAssertEqual(reading.retryAt, reason == "rate_limited" ? now.addingTimeInterval(90) : nil)
        }
        let unavailable = try json(["status": "unavailable", "reason": "network_error", "detail": "untrusted private response body"])
        XCTAssertEqual(try ProviderClient.parseSnapshot(unavailable, at: now).detail, "额度来源暂时无法连接。")
        let unknown = try json(["status": "unavailable", "reason": "untrusted_reason", "retryAt": now.timeIntervalSince1970])
        let reading = try ProviderClient.parseSnapshot(unknown, at: now)
        XCTAssertNil(reading.reason)
        XCTAssertNil(reading.retryAt)
    }

    func testRequestsAndAbsoluteAmountsInferPercentWithoutInventingZeroLimitOrUnlimitedPercent() throws {
        let windows: [[String: Any]] = [
            ["id": "requests", "unit": "requests", "remaining": 25, "limit": 100],
            ["id": "zero", "unit": "tokens", "remaining": 0, "limit": 100],
            ["id": "zero-limit", "unit": "messages", "remaining": 0, "limit": 0],
            ["id": "percent-amount", "unit": "percent", "remaining": 2, "limit": 8],
            ["id": "explicit", "unit": "USD", "remaining": 25, "limit": 100, "remainingPercent": 40],
            ["id": "unlimited", "unit": "requests", "remaining": 25, "limit": 100, "remainingPercent": 40, "unlimited": true]
        ]
        let data = try json(["status": "connected", "lastSuccessAt": now.timeIntervalSince1970, "windows": windows])
        let reading = try ProviderClient.parseSnapshot(data, at: now)
        XCTAssertEqual(reading.windows.map(\.remainingPercent), [25, 0, nil, 25, 40, nil])
        XCTAssertEqual(reading.windows[0].unit, "requests")
        XCTAssertEqual(reading.windows[0].remaining, 25)
        XCTAssertTrue(reading.windows[5].unlimited)
        XCTAssertNil(reading.windows[5].remaining)
        XCTAssertNil(reading.windows[5].limit)
    }

    func testSnapshotFutureTimestampAndMissingTimestampAreStale() throws {
        let future = try snapshot(observed: now.addingTimeInterval(61))
        XCTAssertEqual(try ProviderClient.parseSnapshot(future, at: now).status, .stale)
        let absent = try json(["id": "one", "status": "connected", "windows": [["remainingPercent": 40]]])
        let reading = try ProviderClient.parseSnapshot(absent, at: now)
        XCTAssertEqual(reading.status, .stale)
        XCTAssertNil(reading.lastSuccessAt)
    }

    func testMalformedSuccessTimestampCannotFallbackToFreshCollectionTime() throws {
        for malformed: Any in ["not-a-date", "", true, -1, "2101-01-01T00:00:00Z"] {
            let data = try json(["collectedAt": now.timeIntervalSince1970, "accounts": [["id": "quota", "status": "connected", "lastSuccessAt": malformed, "windows": [["remainingPercent": 40]]]]])
            XCTAssertThrowsError(try ProviderClient.parseSnapshot(data, at: now)) { XCTAssertEqual($0 as? ProviderError, .invalidData) }
        }
        let missing = try json(["collectedAt": now.timeIntervalSince1970, "accounts": [["id": "quota", "status": "connected", "lastSuccessAt": NSNull(), "windows": [["remainingPercent": 40]]]]])
        XCTAssertEqual(try ProviderClient.parseSnapshot(missing, at: now).lastSuccessAt, now)
    }

    func testSnapshotExpiredWindowIsStaleEvenWhenCollectionIsRecent() throws {
        let data = try json(["id": "one", "status": "connected", "lastSuccessAt": now.timeIntervalSince1970, "windows": [["remainingPercent": 40, "resetsAt": now.addingTimeInterval(-1).timeIntervalSince1970]]])
        XCTAssertEqual(try ProviderClient.parseSnapshot(data, at: now).status, .stale)
    }

    func testSnapshotRetainsReserveButItsResetDoesNotExpireVisibleQuota() throws {
        let windows: [[String: Any]] = [
            ["id": "weekly", "remainingPercent": 42, "resetsAt": now.addingTimeInterval(3600).timeIntervalSince1970],
            ["id": "reserve", "remainingPercent": 100, "quotaGroup": "reserve", "resetsAt": now.addingTimeInterval(-1).timeIntervalSince1970]
        ]
        for sourceStatus in ["connected", "stale"] {
            let data = try json(["id": "one", "status": sourceStatus, "lastSuccessAt": now.timeIntervalSince1970,
                                 "windows": windows, "credits": ["remaining": 56_000], "resetCredits": ["available": 3]])
            let reading = try ProviderClient.parseSnapshot(data, at: now)
            XCTAssertEqual(reading.status, sourceStatus == "connected" ? .connected : .stale)
            XCTAssertEqual(reading.isFresh(at: now), sourceStatus == "connected")
            XCTAssertEqual(reading.windows.map(\.group), ["default", "reserve"])
            XCTAssertEqual(reading.visibleWindows.map(\.id), ["weekly"])
            XCTAssertEqual(reading.windows[1].remainingPercent, 100)
            XCTAssertEqual(reading.lastSuccessAt, now)
            XCTAssertEqual(reading.credits, 56_000)
            XCTAssertEqual(reading.resetCardsAvailable, 3)
        }
    }

    func testSnapshotMultipleAccountsRequireExactUnambiguousSelector() throws {
        let account: [String: Any] = ["id": "one", "status": "connected", "windows": [["remainingPercent": 40]]]
        let another: [String: Any] = ["id": "two", "status": "needs_auth"]
        let data = try json(["schemaVersion": 1, "collectedAt": now.timeIntervalSince1970, "accounts": [account, another]])
        XCTAssertThrowsError(try ProviderClient.parseSnapshot(data, at: now)) { XCTAssertEqual($0 as? ProviderError, .invalidConfiguration) }
        XCTAssertThrowsError(try ProviderClient.parseSnapshot(data, sourceAccountID: "missing", at: now))
        XCTAssertEqual(try ProviderClient.parseSnapshot(data, sourceAccountID: "one", at: now).status, .connected)
        XCTAssertEqual(try ProviderClient.parseSnapshot(data, sourceAccountID: "two", at: now).status, .needsAuth)
        let duplicate = try json(["accounts": [account, account]])
        XCTAssertThrowsError(try ProviderClient.parseSnapshot(duplicate, sourceAccountID: "one", at: now))
    }

    func testSnapshotExplicitIdentityDeduplicatesAcrossSourceLocations() throws {
        let data = try json(["id": "alias", "status": "connected", "lastSuccessAt": now.timeIntervalSince1970, "identity": ["provider": "codex", "accountID": "account-123"], "windows": [["remainingPercent": 40]]])
        let first = try ProviderClient.parseSnapshot(data, source: "/first.json", at: now)
        let second = try ProviderClient.parseSnapshot(data, source: "https://example.test/quota", at: now)
        XCTAssertEqual(first.identityKey, second.identityKey)
        XCTAssertEqual(first.identityKey, AccountIdentity.verifiedKey(provider: "codex", accountID: "account-123"))
        XCTAssertFalse(first.identityKey!.contains("account-123"))
    }

    func testSnapshotFallbackIdentityRecordsItsLocationProvenance() throws {
        let data = try json(["id": "synthetic-slot", "status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                             "windows": [["remainingPercent": 40]]])
        let reading = try ProviderClient.parseSnapshot(data, source: "/synthetic.json", at: now)
        XCTAssertEqual(AccountIdentity.provenance(of: try XCTUnwrap(reading.identityKey)), .locationFallback)
    }

    func testSnapshotRejectsInvalidAbsoluteAllowanceAndDuplicateWindows() throws {
        for windows: [[String: Any]] in [
            [["remaining": 11, "limit": 10]],
            [["remaining": -1]],
            [["remainingPercent": false]],
            [["remainingPercent": 20, "unit": "invented"]],
            [["id": "same", "remainingPercent": 20], ["id": "same", "remainingPercent": 30]]
        ] {
            let data = try json(["status": "connected", "windows": windows])
            XCTAssertThrowsError(try ProviderClient.parseSnapshot(data, at: now)) { XCTAssertEqual($0 as? ProviderError, .invalidData) }
        }
    }

    func testSnapshotSupportsUnlimitedAndNumericCreditBalance() throws {
        let data = try json(["status": "connected", "lastSuccessAt": now.timeIntervalSince1970, "windows": [["id": "unlimited", "unlimited": true]], "credits": ["balance": "120.25"], "resetCredits": ["available": 0]])
        let reading = try ProviderClient.parseSnapshot(data, at: now)
        XCTAssertTrue(reading.windows[0].unlimited)
        XCTAssertEqual(reading.credits, 120.25)
        XCTAssertEqual(reading.resetCardsAvailable, 0)
    }

    func testSnapshotResetCardCountRespectsSharedLimitWithoutLosingQuota() throws {
        for key in ["available", "available_count"] {
            for count in [0, 1_000_000, 1_000_001] {
                let data = try json(["status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                    "windows": [["remainingPercent": 40]], "credits": ["remaining": 12.5],
                    "resetCredits": [key: count]])
                let reading = try ProviderClient.parseSnapshot(data, at: now)
                XCTAssertEqual(reading.resetCardsAvailable, count <= 1_000_000 ? count : nil)
                XCTAssertEqual(reading.windows.first?.remainingPercent, 40)
                XCTAssertEqual(reading.credits, 12.5)
                XCTAssertEqual(reading.status, .connected)
            }
        }
    }

    func testSnapshotOversizedResetCardCountAloneDoesNotProvideQuota() throws {
        let data = try json(["status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                             "resetCredits": ["available": 1_000_001]])
        XCTAssertThrowsError(try ProviderClient.parseSnapshot(data, at: now)) {
            XCTAssertEqual($0 as? ProviderError, .invalidData)
        }
    }

    func testCodexResetCardCountRespectsSharedLimitWithoutLosingQuota() throws {
        for key in ["available", "available_count"] {
            for count in [0, 1_000_000, 1_000_001] {
                let data = try json(["rate_limit": ["primary_window": ["used_percent": 60]],
                    "credits": ["balance": "12.5"], "rate_limit_reset_credits": [key: count]])
                let reading = try ProviderClient.parseCodex(data, at: now)
                XCTAssertEqual(reading.resetCardsAvailable, count <= 1_000_000 ? count : nil)
                XCTAssertEqual(reading.windows.first?.remainingPercent, 40)
                XCTAssertEqual(reading.credits, 12.5)
            }
        }
    }

    func testCodexCardDetailsRespectSharedLimitWithoutReplacingValidSummary() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        for count in [1_000_000, 1_000_001] {
            let details = try json(["available_count": count, "credits": [["status": "available"]]])
            let client = ProviderClient(now: { self.now }, credentialKeychain: OAuthFakeKeychain(), httpReader: { request in
                switch request.url?.path {
                case "/backend-api/wham/usage":
                    return Data(#"{"rate_limit":{"primary_window":{"used_percent":60}},"credits":{"balance":"12.5"},"rate_limit_reset_credits":{"available":2}}"#.utf8)
                case "/backend-api/wham/rate-limit-reset-credits": return details
                default: throw ProviderError.invalidConfiguration
                }
            })
            let reading = try await client.fetch(config)
            XCTAssertEqual(reading.resetCardsAvailable, count <= 1_000_000 ? count : 2)
            XCTAssertEqual(reading.resetCards.count, count <= 1_000_000 ? 1 : 0)
            XCTAssertEqual(reading.windows.first?.remainingPercent, 40)
            XCTAssertEqual(reading.credits, 12.5)
        }
    }

    func testCreditStringsRespect64ByteLimitAndKeepShortBalances() throws {
        for (balance, expected) in [("0", 0.0), ("120.25", 120.25),
                                    (String(repeating: "0", count: 63) + "1", 1.0),
                                    (String(repeating: "0", count: 64) + "1", nil)] as [(String, Double?)] {
            for key in ["remaining", "balance"] {
                let snapshot = try json(["status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
                    "windows": [["remainingPercent": 40]], "credits": [key: balance]])
                let codex = try json(["rate_limit": ["primary_window": ["used_percent": 60]], "credits": [key: balance]])
                for reading in [try ProviderClient.parseSnapshot(snapshot, at: now), try ProviderClient.parseCodex(codex, at: now)] {
                    XCTAssertEqual(reading.credits, expected)
                    XCTAssertEqual(reading.windows.first?.remainingPercent, 40)
                }
            }
        }
    }

    func testNearResponseLimitCreditStringIsIgnoredWithoutLosingWindow() throws {
        let balance = String(repeating: "0", count: ProviderClient.maximumBytes - 1_025) + "1"
        let snapshot = try json(["status": "connected", "lastSuccessAt": now.timeIntervalSince1970,
            "windows": [["remainingPercent": 40]], "credits": ["balance": balance]])
        let codex = try json(["rate_limit": ["primary_window": ["used_percent": 60]], "credits": ["balance": balance]])
        for data in [snapshot, codex] {
            XCTAssertLessThan(data.count, ProviderClient.maximumBytes)
            XCTAssertGreaterThan(data.count, ProviderClient.maximumBytes - 1_024)
        }
        for reading in [try ProviderClient.parseSnapshot(snapshot, at: now), try ProviderClient.parseCodex(codex, at: now)] {
            XCTAssertNil(reading.credits)
            XCTAssertEqual(reading.windows.first?.remainingPercent, 40)
            XCTAssertEqual(reading.status, .connected)
        }
    }

    func testURLsRejectCredentialsInQueryUserinfoAndFragments() throws {
        for location in ["http://example.test/quota", "file:///tmp/quota.json", "https://user:password@example.test/", "https://example.test/?token=private", "https://example.test/#secret"] {
            XCTAssertThrowsError(try ProviderClient.validatedURL(location)) { XCTAssertEqual($0 as? ProviderError, .invalidConfiguration) }
        }
        XCTAssertEqual(try ProviderClient.validatedURL("https://example.test/v1/quota").host, "example.test")
    }

    func testHTTPAuthErrorsAreSanitized() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        for code in [401, 403] {
            QuotaURLProtocol.handler = { request, client, proto in
                client.urlProtocol(proto, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(proto, didLoad: Data("private response must not surface".utf8))
                client.urlProtocolDidFinishLoading(proto)
            }
            do { _ = try await mockClient().fetch(config); XCTFail("Expected an authentication error") }
            catch { XCTAssertEqual(error as? ProviderError, code == 401 ? .awaitingClientRefresh : .needsAuth) }
        }
    }

    func testHTTPRejectsOversizedDeclaredAndStreamedBodies() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        for declared in [true, false] {
            QuotaURLProtocol.handler = { request, client, proto in
                let headers = declared ? ["Content-Length": "\(ProviderClient.maximumBytes + 1)"] : [:]
                client.urlProtocol(proto, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                if !declared { client.urlProtocol(proto, didLoad: Data(repeating: 32, count: ProviderClient.maximumBytes + 1)) }
                client.urlProtocolDidFinishLoading(proto)
            }
            do { _ = try await mockClient().fetch(config); XCTFail("Expected size rejection") }
            catch { XCTAssertEqual(error as? ProviderError, .invalidData) }
        }
    }

    func testCodexFetchUsesFixedEndpointAndRejectsAccountMismatch() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        QuotaURLProtocol.handler = { request, client, proto in
            XCTAssertEqual(request.url?.absoluteString, "https://chatgpt.com/backend-api/wham/usage")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-ID"), "fixture-account")
            let body = Data(#"{"account_id":"different-account","rate_limit":{"primary_window":{"used_percent":10}}}"#.utf8)
            client.urlProtocol(proto, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: body)
            client.urlProtocolDidFinishLoading(proto)
        }
        do { _ = try await mockClient().fetch(config); XCTFail("Expected account mismatch rejection") }
        catch { XCTAssertEqual(error as? ProviderError, .invalidData) }
    }

    func testMalformedResponseIsNotDisplayedAsEmptyQuota() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        QuotaURLProtocol.handler = { request, client, proto in
            client.urlProtocol(proto, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: Data("not json".utf8))
            client.urlProtocolDidFinishLoading(proto)
        }
        do { _ = try await mockClient().fetch(config); XCTFail("Expected invalid data") }
        catch { XCTAssertEqual(error as? ProviderError, .invalidData) }
    }

    func testCredentialsNeverEnterReturnedReading() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        QuotaURLProtocol.handler = { request, client, proto in
            let body = Data(#"{"account_id":"fixture-account","rate_limit":{"primary_window":{"used_percent":10}}}"#.utf8)
            client.urlProtocol(proto, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: body)
            client.urlProtocolDidFinishLoading(proto)
        }
        let reading = try await mockClient().fetch(config)
        let encoded = String(data: try JSONEncoder().encode(reading), encoding: .utf8)!
        XCTAssertFalse(encoded.contains("fixture-secret"))
        XCTAssertFalse(encoded.contains("fixture-account"))
        XCTAssertEqual(reading.identityKey, AccountIdentity.verifiedKey(provider: "codex", accountID: "fixture-account"))
    }

    func testHTTPRedirectCannotForwardProviderCredentials() async throws {
        let config = try fixtureAccount()
        defer { try? FileManager.default.removeItem(atPath: config.location) }
        var requestCount = 0
        QuotaURLProtocol.handler = { request, client, proto in
            requestCount += 1
            let destination = URL(string: "https://different.example.test/collect")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": destination.absoluteString])!
            client.urlProtocol(proto, wasRedirectedTo: URLRequest(url: destination), redirectResponse: response)
            client.urlProtocolDidFinishLoading(proto)
        }
        do { _ = try await mockClient().fetch(config); XCTFail("Expected redirect rejection") }
        catch { XCTAssertEqual(error as? ProviderError, .invalidConfiguration) }
        XCTAssertEqual(requestCount, 1)
    }

    func testGrokACPFallsBackToLegacyBillingAndRejectsServerExecution() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-acp-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("fixture-cli")
        let trace = directory.appendingPathComponent("trace.jsonl")
        // This local fake CLI never reads a real credential or reaches a network.
        let script = """
        #!/bin/sh
        IFS= read -r first
        printf '%s\\n' "$first" > '\(trace.path)'
        printf '%s\\n' '{"jsonrpc":"2.0","id":99,"method":"session/request_permission","params":{}}'
        IFS= read -r rejection
        printf '%s\\n' "$rejection" >> '\(trace.path)'
        printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        IFS= read -r second
        printf '%s\\n' "$second" >> '\(trace.path)'
        printf '%s\\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Method not found"}}'
        IFS= read -r third
        printf '%s\\n' "$third" >> '\(trace.path)'
        printf '%s\\n' '{"jsonrpc":"2.0","id":3,"result":{"config":{"creditUsagePercent":20}}}'
        while IFS= read -r ignored; do :; done
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = AccountConfig(provider: .grok, name: "Fixture", method: .grokCLI, location: executable.path)
        let reading = try await mockClient().fetch(config)
        XCTAssertEqual(reading.windows.first?.remainingPercent, 80)
        let messages = try String(contentsOf: trace).split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages[0]["method"] as? String, "initialize")
        XCTAssertEqual(messages[1]["id"] as? Int, 99)
        XCTAssertEqual((messages[1]["error"] as? [String: Any])?["code"] as? Int, -32601)
        XCTAssertEqual(messages[2]["method"] as? String, "_x.ai/account/usage")
        XCTAssertEqual(messages[3]["method"] as? String, "_x.ai/billing", "A 1.x CLI without the usage method falls back to billing.")
        XCTAssertEqual((messages[3]["params"] as? [String: Any])?["action"] as? String, "get")
        XCTAssertEqual(reading.identityKey, "grok:default-login")
        let otherExecutable = directory.appendingPathComponent("other-installation")
        try Data(script.utf8).write(to: otherExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: otherExecutable.path)
        var otherConfig = config
        otherConfig.location = otherExecutable.path
        let otherReading = try await mockClient().fetch(otherConfig)
        XCTAssertEqual(otherReading.identityKey, reading.identityKey, "Binary paths must not split the shared login identity.")
    }

    func testSSHArgumentsUseStrictBatchTransportAndOnlyQuotedReadCommand() throws {
        let path = "/srv/private/it's $(not-a-command); quota.json"
        let args = try ProviderClient.buildSSHArguments(host: "quota-host", path: path)
        XCTAssertEqual(Array(args.dropLast()), ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no", "-o", "RequestTTY=no", "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1", "--", "quota-host"])
        XCTAssertEqual(args.last, "cat -- '/srv/private/it'\\''s $(not-a-command); quota.json'")
        let sudoArgs = try ProviderClient.buildSSHArguments(host: "quota-host", path: "/srv/quota.json", useSudo: true)
        XCTAssertEqual(sudoArgs.last, "sudo -n cat -- '/srv/quota.json'")
    }

    func testSSHRejectsHostOptionsUsernamesAndControlCharacters() throws {
        for host in ["", "-oProxyCommand=anything", "user@host", "host;anything", "host\nnext", "host\n", String(repeating: "a", count: 102)] {
            XCTAssertThrowsError(try ProviderClient.buildSSHArguments(host: host, path: "/srv/quota.json")) { XCTAssertEqual($0 as? ProviderError, .invalidConfiguration) }
        }
        for path in ["quota.json", "~/quota.json", "/srv/quota\n.json", "/srv/\u{0}quota", "/" + String(repeating: "a", count: 4096)] {
            XCTAssertThrowsError(try ProviderClient.buildSSHArguments(host: "quota-host", path: path)) { XCTAssertEqual($0 as? ProviderError, .invalidConfiguration) }
        }
    }

    func testSharedSnapshotSourceCoalescesAccountsAndBrieflyCachesDocument() async throws {
        let cache = SnapshotSourceCache()
        let counter = SnapshotLoaderCounter()
        let loader: @Sendable () async throws -> Data = {
            await counter.increment()
            try await Task.sleep(nanoseconds: 20_000_000)
            return Data("fixture-source-document".utf8)
        }
        async let first = cache.read(key: "same-source", loader: loader)
        async let second = cache.read(key: "same-source", loader: loader)
        let results = try await [first, second]
        XCTAssertEqual(results[0], results[1])
        _ = try await cache.read(key: "same-source", loader: loader)
        let count = await counter.value
        XCTAssertEqual(count, 1)
        _ = try await cache.read(key: "other-source", loader: loader)
        let updatedCount = await counter.value
        XCTAssertEqual(updatedCount, 2)
    }

    func testFailedSnapshotRowsDoNotInventSuccessfulReadFromCollectionTime() throws {
        for status in ["needs_auth", "not_configured", "unavailable", "unsupported", "stale"] {
            let data = try json(["collectedAt": now.timeIntervalSince1970, "accounts": [["id": "account", "status": status, "windows": [], "detail": "untrusted upstream detail"]]])
            let reading = try ProviderClient.parseSnapshot(data, at: now)
            XCTAssertNil(reading.lastSuccessAt, "No successful quota observation for \(status)")
            XCTAssertEqual(reading.checkedAt, now)
            XCTAssertFalse(reading.detail.isEmpty)
            XCTAssertFalse(reading.detail.contains("untrusted upstream"))
            if status == "needs_auth" { XCTAssertEqual(reading.detail, ProviderError.needsAuth.message) }
        }
        let historical = now.addingTimeInterval(-600)
        let data = try json(["collectedAt": now.timeIntervalSince1970, "accounts": [["id": "account", "status": "needs_auth", "lastSuccessAt": historical.timeIntervalSince1970]]])
        XCTAssertEqual(try ProviderClient.parseSnapshot(data, at: now).lastSuccessAt, historical)
        let pooled = try json(["status": "unavailable", "reason": "pooled"])
        XCTAssertEqual(try ProviderClient.parseSnapshot(pooled, at: now).detail, "此账号使用共享额度，来源未提供独立余量。")
    }

    func testSharedSnapshotSourceExpiresAndCachesFailuresWithoutRerunningSSH() async throws {
        let cache = SnapshotSourceCache(ttl: 0.01)
        let counter = SnapshotLoaderCounter()
        let loader: @Sendable () async throws -> Data = { await counter.increment(); throw ProviderError.unavailable }
        for _ in 0..<2 {
            do { _ = try await cache.read(key: "failing-source", loader: loader); XCTFail("Expected failure") }
            catch { XCTAssertEqual(error as? ProviderError, .unavailable) }
        }
        let initialCount = await counter.value
        XCTAssertEqual(initialCount, 1)
        try await Task.sleep(nanoseconds: 30_000_000)
        do { _ = try await cache.read(key: "failing-source", loader: loader); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? ProviderError, .unavailable) }
        let finalCount = await counter.value
        XCTAssertEqual(finalCount, 2)
    }

    func testSnapshotProcessCapturesCompleteOutputAndRejectsFailureOversizeAndTimeout() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-process-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func executable(_ name: String, body: String) throws -> String {
            let file = directory.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file.path
        }
        let success = try executable("success", body: "printf '%s' '{\"status\":\"connected\"}'")
        let result = try await SnapshotProcessReader().read(executable: success, arguments: [])
        XCTAssertEqual(String(data: result, encoding: .utf8), #"{"status":"connected"}"#)
        let failure = try executable("failure", body: "printf '%s' 'must not surface'; exit 7")
        do { _ = try await SnapshotProcessReader().read(executable: failure, arguments: []); XCTFail("Expected exit failure") }
        catch { XCTAssertEqual(error as? ProviderError, .unavailable) }
        let oversized = try executable("oversized", body: "printf '%s' '123456789'")
        do { _ = try await SnapshotProcessReader().read(executable: oversized, arguments: [], maximumBytes: 8); XCTFail("Expected size rejection") }
        catch { XCTAssertEqual(error as? ProviderError, .invalidData) }
        let timeout = try executable("timeout", body: "exec /bin/sleep 30")
        let started = Date()
        do { _ = try await SnapshotProcessReader().read(executable: timeout, arguments: [], timeout: 0.1); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? ProviderError, .unavailable) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    private func snapshot(observed: Date) throws -> Data {
        try json(["schemaVersion": 1, "collectedAt": observed.timeIntervalSince1970, "accounts": [["id": "one", "status": "connected", "checkedAt": observed.timeIntervalSince1970, "lastSuccessAt": observed.timeIntervalSince1970, "windows": [["id": "weekly", "remainingPercent": 40]]]]])
    }
    private func fixtureAccount() throws -> AccountConfig {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-fixture-\(UUID().uuidString).json")
        try Data(#"{"tokens":{"access_token":"fixture-secret","account_id":"fixture-account"}}"#.utf8).write(to: url)
        return AccountConfig(provider: .codex, name: "Fixture", method: .localFile, location: url.path)
    }
    private func mockClient() -> ProviderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuotaURLProtocol.self]
        return ProviderClient(sessionConfiguration: config, now: { self.now }, credentialKeychain: OAuthFakeKeychain())
    }
}

private final class QuotaURLProtocol: URLProtocol {
    static var handler: ((URLRequest, URLProtocolClient, URLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let client, let handler = Self.handler else { return }
        handler(request, client, self)
    }
    override func stopLoading() {}
}

private actor SnapshotLoaderCounter {
    var value = 0
    func increment() { value += 1 }
}
