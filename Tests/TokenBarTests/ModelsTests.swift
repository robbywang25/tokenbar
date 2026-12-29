import XCTest
@testable import TokenBar

final class ModelsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    func testObservationTimeSelectsEarliestSuccessSourceOrMetric() {
        var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now)
        XCTAssertEqual(reading.observationTime, now)
        reading.usageMetrics = []
        XCTAssertEqual(reading.observationTime, now)
        reading.sourceCollectedAt = now.addingTimeInterval(-10)
        XCTAssertEqual(reading.observationTime, reading.sourceCollectedAt)
        let metrics = [-5.0, -30, -20].enumerated().map { index, offset in
            UsageMetric(id: "metric-\(index)", label: "用量", value: 1, unit: "requests",
                startsAt: now.addingTimeInterval(-3600), endsAt: now,
                observedAt: now.addingTimeInterval(offset))
        }
        reading.usageMetrics = metrics
        XCTAssertEqual(reading.observationTime, now.addingTimeInterval(-30))
        reading.usageMetrics = metrics.reversed()
        XCTAssertEqual(reading.observationTime, now.addingTimeInterval(-30))
        reading.sourceCollectedAt = now.addingTimeInterval(-40)
        XCTAssertEqual(reading.observationTime, reading.sourceCollectedAt)
        reading.sourceCollectedAt = now.addingTimeInterval(10)
        reading.usageMetrics = [metrics[0]]
        reading.lastSuccessAt = now.addingTimeInterval(-60)
        XCTAssertEqual(reading.observationTime, reading.lastSuccessAt)
        reading.sourceCollectedAt = nil
        reading.lastSuccessAt = now
        XCTAssertEqual(reading.observationTime, metrics[0].observedAt)
        reading.lastSuccessAt = nil
        XCTAssertNil(reading.observationTime, "Source and metric times cannot substitute for a successful quota read")
    }

    func testMenuAgentPrefixUsesProductLabelsAndBoundsSafeCustomNames() {
        for (provider, expected): (ProviderKind, String) in [(.codex, "Codex"), (.claude, "Claude"), (.grok, "Grok")] {
            let account = AccountConfig(provider: provider, name: "Legacy Personal Name", method: .localFile, location: "", serviceLabel: "person@example.com")
            XCTAssertEqual(account.menuAgentPrefix, expected)
        }
        let mappings = ["OpenAI": "OpenAI", "ChatGPT": "ChatGPT", "OpenAI Codex": "Codex", " cOdEx ": "Codex", "Claude Code": "Claude", "ANTHROPIC": "Anthropic",
                        "Grok Build": "Grok", "x.AI": "xAI", "grok-bot": "GrokBot", "  CURSOR ": "Cursor",
                        "  QA   Agent  ": "QA Agent", "abcdefghijkl": "abcdefgh…", "开发智能助手工具平台": "开发智能助手工具…",
                        "E\u{301}quipeAI": "ÉquipeAI"]
        for (label, expected) in mappings {
            let account = AccountConfig(provider: .snapshot, name: "Legacy Personal Name", method: .snapshotFile, location: "", serviceLabel: label)
            XCTAssertEqual(account.menuAgentPrefix, expected)
        }
        for label: String? in [nil, "", "   ", "person@example.com", "https://example.com", "Agent\nOther", "Agent\tOther", "Agent\u{0}Other"] {
            let account = AccountConfig(provider: .snapshot, name: "Never Use Legacy Name", method: .snapshotFile, location: "", serviceLabel: label)
            XCTAssertEqual(account.menuAgentPrefix, "JSON")
        }
    }

    func testLegacyCachedReadingDecodesWithoutNewContractFields() throws {
        let legacy: [String: Any] = ["status": "connected", "checkedAt": now.timeIntervalSinceReferenceDate,
                                    "lastSuccessAt": now.timeIntervalSinceReferenceDate, "windows": [],
                                    "unlimitedCredits": false, "resetCards": [], "detail": ""]
        let reading = try JSONDecoder().decode(AccountReading.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(reading.planName)
        XCTAssertNil(reading.sourceCollectedAt)
        XCTAssertNil(reading.sourceCollectedAtPresent)
        XCTAssertNil(reading.reason)
        XCTAssertNil(reading.retryAt)
        XCTAssertTrue(reading.isFresh(at: now))
    }

    func testSourceFreshnessSurvivesCacheRoundTripAndCannotBeOverriddenByRecentSuccess() throws {
        var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now)
        reading.sourceCollectedAtPresent = true
        XCTAssertFalse(reading.isFresh(at: now))
        for source in [now.addingTimeInterval(-121), now.addingTimeInterval(61)] {
            reading.sourceCollectedAt = source
            XCTAssertFalse(reading.isFresh(at: now))
        }
        reading.sourceCollectedAt = now
        XCTAssertTrue(reading.isFresh(at: now))
        reading.sourceCollectedAt = nil
        let restored = try JSONDecoder().decode(AccountReading.self, from: JSONEncoder().encode(reading))
        XCTAssertEqual(restored.sourceCollectedAtPresent, true)
        XCTAssertFalse(restored.isFresh(at: now))
        XCTAssertEqual(restored.displayStatus(at: now), .stale)
    }

    func testLegacyMenuMetricPreferencesDecodeAndCreditsCannotCollideWithWindows() throws {
        let accountID = UUID()
        let data = try JSONSerialization.data(withJSONObject: ["accountID": accountID.uuidString, "windowID": "credits", "accountName": "Personal", "windowLabel": "每周", "group": "default"])
        let legacy = try JSONDecoder().decode(MenuQuotaMetric.self, from: data)
        XCTAssertNil(legacy.kind)
        XCTAssertEqual(legacy.id, accountID.uuidString + "/credits")
        let credits = MenuQuotaMetric(accountID: accountID, windowID: "", accountName: "Personal", windowLabel: "剩余点数", group: "credits", kind: .credits)
        XCTAssertNotEqual(credits.id, legacy.id)
        XCTAssertNotEqual(credits.id, MenuQuotaMetric.selectionID(accountID: accountID, windowID: "#credits"))
        XCTAssertEqual(try JSONDecoder().decode(MenuQuotaMetric.self, from: JSONEncoder().encode(credits)), credits)
    }

    func testFreshnessNeverPromotesExpiredOrFutureReadings() {
        var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now)
        XCTAssertTrue(reading.isFresh(at: now))
        reading.lastSuccessAt = now.addingTimeInterval(-121)
        XCTAssertFalse(reading.isFresh(at: now))
        XCTAssertEqual(reading.displayStatus(at: now), .stale)
        reading.lastSuccessAt = now.addingTimeInterval(61)
        XCTAssertFalse(reading.isFresh(at: now))
        reading.lastSuccessAt = now
        reading.windows = [QuotaWindow(id: "w", label: "每周", remainingPercent: 50, resetsAt: now)]
        XCTAssertFalse(reading.isFresh(at: now))
        reading.windows = []; reading.status = .needsAuth
        XCTAssertFalse(reading.isFresh(at: now))
        XCTAssertEqual(reading.displayStatus(at: now), .needsAuth)
    }

    func testReserveIsHiddenWithoutChangingRawWindowsCreditsCardsOrEncoding() throws {
        let windows = [
            QuotaWindow(id: "default", label: "每周", remainingPercent: 35),
            QuotaWindow(id: "reserve", label: "每周", remainingPercent: 100, group: "reserve", model: "Luna"),
            QuotaWindow(id: "review", label: "每周", remainingPercent: 75, group: "code-review"),
            QuotaWindow(id: "extra", label: "5 小时", remainingPercent: 90, group: "additional")
        ]
        var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: windows,
            credits: 123.5, resetCardsAvailable: 0, resetCards: [ResetCard(status: "available", expiresAt: now.addingTimeInterval(3600))])
        XCTAssertEqual(reading.visibleWindows.map(\.id), ["default", "review", "extra"])
        XCTAssertEqual(reading.windows, windows)
        XCTAssertEqual(try JSONDecoder().decode(AccountReading.self, from: JSONEncoder().encode(reading)), reading)
        reading.windows = [windows[1]]
        XCTAssertTrue(reading.visibleWindows.isEmpty)
        XCTAssertTrue(reading.hasVisibleSupplementalQuota)
        XCTAssertTrue(reading.hasVisibleQuota)
        XCTAssertEqual(reading.credits, 123.5)
        XCTAssertEqual(reading.resetCardsAvailable, 0)
        reading.credits = nil; reading.resetCardsAvailable = nil
        XCTAssertFalse(reading.hasVisibleQuota)
        reading.unlimitedCredits = true
        XCTAssertTrue(reading.hasVisibleQuota)
    }

    func testExpiredReserveDoesNotExpireVisibleQuotasOrChangeExplicitSourceStatus() {
        let primary = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42, resetsAt: now.addingTimeInterval(3600))
        let reserve = QuotaWindow(id: "reserve", label: "每周", remainingPercent: 100, resetsAt: now, group: "reserve")
        var reading = AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now, windows: [primary, reserve], credits: 100)
        XCTAssertTrue(reading.isFresh(at: now))
        XCTAssertEqual(reading.displayStatus(at: now), .connected)
        XCTAssertEqual(reading.windows[1].resetsAt, now)
        reading.windows[0].resetsAt = now
        XCTAssertFalse(reading.isFresh(at: now))
        reading.windows = [reserve]
        XCTAssertTrue(reading.isFresh(at: now))
        for status: ReadingStatus in [.stale, .needsAuth, .unavailable, .notConfigured, .unsupported] {
            reading.status = status
            XCTAssertFalse(reading.isFresh(at: now))
            XCTAssertEqual(reading.displayStatus(at: now), status)
        }
        reading.status = .connected; reading.lastSuccessAt = now.addingTimeInterval(-121)
        XCTAssertFalse(reading.isFresh(at: now))
    }

    func testReserveCannotProducePacingOrResetAlert() {
        let reserve = QuotaWindow(id: "reserve", label: "每周", remainingPercent: 94,
            resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-601200), group: "reserve")
        XCTAssertNil(reserve.alert(at: now))
        var primary = reserve; primary.group = "default"
        XCTAssertEqual(primary.alert(at: now), "即将重置")
    }

    func testUnlimitedWindowCannotProduceResetOrPacingAlert() {
        for (secondsToReset, expected): (Double, String) in [(3600, "即将重置"), (172800, "使用偏慢")] {
            var window = QuotaWindow(id: "unlimited", label: "每周", remainingPercent: 94,
                resetsAt: now.addingTimeInterval(secondsToReset), startsAt: now.addingTimeInterval(-601200))
            XCTAssertEqual(window.alert(at: now), expected, "The finite control must qualify for the alert.")
            window.unlimited = true
            XCTAssertEqual(window.displayValue, "不限量")
            XCTAssertNil(window.alert(at: now), "Unlimited windows have no remaining-quota cycle to alert about.")
        }
    }

    func testUnknownAndZeroAreDistinct() {
        let unknown = QuotaWindow(id: "a", label: "额度", remainingPercent: nil)
        let zero = QuotaWindow(id: "b", label: "额度", remainingPercent: 0)
        XCTAssertEqual(unknown.displayValue, "未提供")
        XCTAssertEqual(zero.displayValue, "0%")
    }

    func testTinyPositivePercentRemainsVisibleAtOneDecimalPrecision() {
        for percent in [Double.leastNonzeroMagnitude, 0.001, 0.049, 0.05, 0.099] {
            let window = QuotaWindow(id: "tiny", label: "额度", remainingPercent: percent)
            XCTAssertEqual(window.displayValue, "<0.1%", "Preserve positive balance: \(percent)")
        }
        XCTAssertEqual(QuotaWindow(id: "zero", label: "额度", remainingPercent: 0).displayValue, "0%")
        XCTAssertEqual(QuotaWindow(id: "unknown", label: "额度", remainingPercent: nil).displayValue, "未提供")
        XCTAssertEqual(QuotaWindow(id: "boundary", label: "额度", remainingPercent: 0.1).displayValue, "0.1%")
        XCTAssertEqual(QuotaWindow(id: "normal", label: "额度", remainingPercent: 12.34).displayValue, "12.3%")
        XCTAssertEqual(QuotaWindow(id: "unlimited", label: "额度", remainingPercent: 0.001, unlimited: true).displayValue, "不限量")
    }

    func testNegativeZeroQuotaDisplaysWithoutMinusSign() throws {
        let percent = QuotaWindow(id: "zero", label: "额度", remainingPercent: -0.0)
        let amount = QuotaWindow(id: "zero", label: "额度", remainingPercent: nil, remaining: -0.0, unit: "tokens")
        for window in [percent, amount] {
            let decoded = try JSONDecoder().decode(QuotaWindow.self, from: JSONEncoder().encode(window))
            XCTAssertEqual(window.displayValue, window.remainingPercent == nil ? "0 tokens" : "0%")
            XCTAssertEqual(decoded.displayValue, window.displayValue)
        }
        XCTAssertEqual(percent.remainingPercent?.sign, .minus, "Preserve the source value")
        XCTAssertEqual(amount.remaining?.sign, .minus, "Preserve the source value")
        var fallback = amount
        fallback.remainingPercent = 101
        XCTAssertEqual(fallback.displayValue, "0 tokens")
    }

    func testInvalidQuotaPercentDisplaysUnknownOrFallsBackToValidAmount() {
        for percent in [101, -1, Double.greatestFiniteMagnitude, .infinity, -.infinity, .nan] {
            var window = QuotaWindow(id: "invalid", label: "额度", remainingPercent: percent, unit: "tokens")
            XCTAssertEqual(window.displayValue, "未提供", "Reject invalid percentage: \(percent)")
            window.remaining = 12.5
            XCTAssertEqual(window.displayValue, "12.5 tokens", "Use valid amount instead of invalid percentage: \(percent)")
            window.remaining = -1
            XCTAssertEqual(window.displayValue, "未提供")
            window.remaining = 0
            XCTAssertEqual(window.displayValue, "0 tokens", "Zero is a valid fallback")
        }
    }

    func testQuotaAmountRequiresFiniteNonnegativeValueWithoutClamping() {
        for amount in [-1, -Double.leastNonzeroMagnitude, Double.infinity, -.infinity, .nan] {
            let window = QuotaWindow(id: "invalid", label: "额度", remainingPercent: nil, remaining: amount, unit: "tokens")
            XCTAssertEqual(window.displayValue, "未提供", "Reject invalid amount: \(amount)")
        }
        for amount in [0, Double.leastNonzeroMagnitude, 0.001, 12.5, Double.greatestFiniteMagnitude] {
            let window = QuotaWindow(id: "valid", label: "额度", remainingPercent: nil, remaining: amount, unit: "tokens")
            let expected = amount > 0 && amount < 0.01 ? "<0.01" : amount.formatted(.number.precision(.fractionLength(0...2)))
            XCTAssertEqual(window.displayValue, expected + " tokens")
            XCTAssertEqual(window.remaining, amount)
        }
        var window = QuotaWindow(id: "priority", label: "额度", remainingPercent: 100, remaining: -1)
        XCTAssertEqual(window.displayValue, "100%", "Valid percentage keeps priority over an invalid amount")
        window.remainingPercent = .nan
        window.unlimited = true
        XCTAssertEqual(window.displayValue, "不限量")
    }

    func testDecodedInvalidCachedQuotaIsNotDisplayedAsValidPercent() throws {
        let original = QuotaWindow(id: "cached", label: "额度", remainingPercent: 101)
        let cached = try JSONDecoder().decode(QuotaWindow.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(cached.remainingPercent, 101, "Keep the cached source value unchanged")
        XCTAssertEqual(cached.displayValue, "未提供")
    }

    func testPacingOnlyAppliesToDefinedLongWindows() {
        var window = QuotaWindow(id: "w", label: "每周", remainingPercent: 94,
            resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-601200))
        XCTAssertEqual(window.alert(at: now), "即将重置")
        window.resetsAt = now.addingTimeInterval(172800)
        XCTAssertEqual(window.alert(at: now), "使用偏慢")
        window.startsAt = nil
        XCTAssertNil(window.alert(at: now))
        window.startsAt = now.addingTimeInterval(-14400); window.resetsAt = now.addingTimeInterval(3600)
        XCTAssertNil(window.alert(at: now))
    }

    func testConfigurableResetAlertIncludesExactTimeAndRemainingBoundaries() {
        var window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 40,
            resetsAt: now.addingTimeInterval(6 * 3600), startsAt: now.addingTimeInterval(-7 * 86400))
        XCTAssertEqual(window.alert(at: now, resetHours: 6, resetMinimumPercent: 40), "即将重置")
        window.resetsAt = now.addingTimeInterval(6 * 3600 + 1)
        XCTAssertEqual(window.alert(at: now, resetHours: 6, resetMinimumPercent: 40), "使用偏慢")
        window.resetsAt = now.addingTimeInterval(6 * 3600)
        window.remainingPercent = 39.999
        XCTAssertEqual(window.alert(at: now, resetHours: 6, resetMinimumPercent: 40), "使用偏慢")
        window.remainingPercent = nil
        XCTAssertNil(window.alert(at: now, resetHours: 6, resetMinimumPercent: 40))
        window.remainingPercent = 40
        window.resetsAt = now
        XCTAssertNil(window.alert(at: now, resetHours: 6, resetMinimumPercent: 40))
        window.resetsAt = now.addingTimeInterval(-1)
        XCTAssertNil(window.alert(at: now, resetHours: 6, resetMinimumPercent: 40))
    }

    func testResetAlertIncludesEveryAllowedThresholdEvenWithoutSlowPacing() {
        for hours in NoticePreferences.resetHourOptions {
            for percent in stride(from: 10, through: 80, by: 10) {
                let reset = now.addingTimeInterval(Double(hours) * 3600)
                let window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: Double(percent),
                    resetsAt: reset, startsAt: reset.addingTimeInterval(-7 * 86400))
                XCTAssertEqual(window.alert(at: now, resetHours: hours, resetMinimumPercent: percent), "即将重置",
                    "Include exact boundaries: \(hours) hours, \(percent) percent.")
            }
        }
        var window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 10,
            resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-601_200))
        window.remainingPercent = 9.999
        XCTAssertNil(window.alert(at: now, resetHours: 1, resetMinimumPercent: 10))
        window.remainingPercent = 10
        window.resetsAt = now.addingTimeInterval(3601)
        XCTAssertNil(window.alert(at: now, resetHours: 1, resetMinimumPercent: 10))
        window.resetsAt = now
        XCTAssertNil(window.alert(at: now, resetHours: 1, resetMinimumPercent: 10))
    }

    func testDefaultResetAlertKeepsTwentyFourHoursAndTwentyPercent() {
        var window = QuotaWindow(id: "weekly", label: "每周", remainingPercent: 20,
            resetsAt: now.addingTimeInterval(86400), startsAt: now.addingTimeInterval(-30 * 86400))
        XCTAssertEqual(window.alert(at: now), "即将重置")
        window.resetsAt = now.addingTimeInterval(86401)
        XCTAssertEqual(window.alert(at: now), "使用偏慢")
        window.resetsAt = now.addingTimeInterval(86400)
        window.remainingPercent = 19.999
        XCTAssertEqual(window.alert(at: now), "使用偏慢")
    }

    func testResetHistoryWithoutCycleStartStillDecodesAndInvalidStartDoesNotLoseReset() throws {
        let legacy = Data(#"{"id":"custom","label":"额度","group":"default","resetsAt":800000000}"#.utf8)
        let record = try JSONDecoder().decode(QuotaResetRecord.self, from: legacy)
        XCTAssertNil(record.startsAt)
        XCTAssertTrue(QuotaResetRecord.isStorable(record))
        var window = QuotaWindow(id: "custom", label: "额度", remainingPercent: 40,
            resetsAt: now.addingTimeInterval(3600), startsAt: now.addingTimeInterval(-14400))
        XCTAssertEqual(QuotaResetRecord(window: window)?.startsAt, window.startsAt)
        window.startsAt = window.resetsAt
        let invalidStart = try XCTUnwrap(QuotaResetRecord(window: window))
        XCTAssertNil(invalidStart.startsAt)
        XCTAssertEqual(invalidStart.resetsAt, window.resetsAt)
    }

    @MainActor func testDemoDoesNotWriteAccountsOrCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "TokenBarModelsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "showsAgentPrefix.v1")
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(directory: directory, startTimers: false, defaults: defaults)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        store.loadDemo()
        XCTAssertTrue(store.isDemo)
        XCTAssertEqual(store.accounts.count, 3)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "32%")
        let metric = try XCTUnwrap(store.menuBarPresenter.availableMenuMetrics.last)
        if let metric = store.menuBarPresenter.availableMenuMetrics.first(where: { $0.kind != .credits && $0.accountID == metric.accountID && $0.windowID == metric.windowID }) { store.menuBarPresenter.setMenuMetric(metric, enabled: true) }
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "32% · 94%")
        XCTAssertNil(defaults.object(forKey: "menuQuotaSelection.v1"))
        XCTAssertNil(defaults.object(forKey: "menuQuotaMetrics.v1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "Demo must not seed real presets or write profile state")
        store.exitDemo()
        XCTAssertTrue(store.accounts.isEmpty)
        XCTAssertTrue(store.readings.isEmpty)
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "—")
    }

    func testAntigravityMenuPrefixAndAdditiveConfigurationFields() throws {
        let antigravity = AccountConfig(provider: .snapshot, name: "Antigravity", method: .snapshotFile, location: "", serviceLabel: "Antigravity")
        XCTAssertEqual(antigravity.menuAgentPrefix, "Antigravity")

        let json: [String: Any] = [
            "schemaVersion": 1,
            "issuer": "https://auth.robby.wang",
            "clientID": "tokenbar-macos",
            "audience": "https://god.robby.wang/api/tokenbar/v1",
            "apiURL": "https://god.robby.wang/api/tokenbar/v1",
            "scopes": ["openid", "offline_access", "god.tokenbar.read", "god.tokenbar.sync"],
            "authentication": "device_authorization",
            "switchSyncDefault": true,
            "accountWebURL": "https://account.robby.wang/",
            "catalogVersion": 1,
            "catalogURL": "https://god.robby.wang/api/tokenbar/v1/catalog",
        ]
        let config = try JSONDecoder().decode(GodConfiguration.self, from: JSONSerialization.data(withJSONObject: json))
        try config.validate(origin: "https://god.robby.wang")
        XCTAssertEqual(config.resolvedAccountWebURL.absoluteString, "https://account.robby.wang/")
        XCTAssertEqual(config.catalogVersion, 1)
    }
}
