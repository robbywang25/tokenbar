import XCTest
@testable import TokenBar

final class ResetCalendarTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-10-15T00:00:00Z")!

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
    private func account(_ name: String = "first@example.test", enabled: Bool = true) -> AccountConfig {
        AccountConfig(provider: .snapshot, name: name, method: .snapshotFile,
                      location: "/synthetic.json", enabled: enabled, serviceLabel: "Codex")
    }
    private func window(_ id: String = "weekly", reset: Date?) -> QuotaWindow {
        QuotaWindow(id: id, label: "每周", remainingPercent: 42, resetsAt: reset)
    }
    private func reading(_ windows: [QuotaWindow], status: ReadingStatus = .connected) -> AccountReading {
        AccountReading(status: status, checkedAt: now, lastSuccessAt: now, windows: windows)
    }
    private func model(_ accounts: [AccountConfig], _ readings: [UUID: AccountReading], at: Date? = nil) -> ResetCalendarModel {
        ResetCalendarModel(accounts: accounts, readings: readings, now: at ?? now, identity: { $0.name })
    }
    private func calendar(_ zone: String = "Asia/Singapore") -> Calendar {
        ResetCalendarDates.calendar(timeZone: TimeZone(identifier: zone)!)
    }

    func testVisibleWindowsRetainDistinctAccountsGroupsModelsAndResetInstants() {
        let first = account(), second = account("second@example.test")
        let reset = now.addingTimeInterval(86_400)
        let weekly = window(reset: reset)
        var additional = weekly; additional.group = "additional"; additional.model = "model-a"
        var reserve = weekly; reserve.group = "reserve"
        var later = weekly; later.resetsAt = reset.addingTimeInterval(3600)
        let result = model([first, first, second], [first.id: reading([weekly, weekly, additional, reserve, later]),
                                                 second.id: reading([weekly])])
        XCTAssertEqual(result.events.count, 4)
        XCTAssertEqual(Set(result.events.map(\.id)).count, 4)
        XCTAssertTrue(result.events.allSatisfy { $0.status == .scheduled })
        XCTAssertTrue(result.events.contains { $0.windowLabel == "附加 · 每周 · model-a" })
        XCTAssertEqual(result.events.last?.resetsAt, later.resetsAt)
        XCTAssertEqual(result.events.filter { $0.accountName == second.name }.count, 1)
    }

    func testUnknownDatesAndUnconfiguredAccountsStayMissingNotInvented() {
        let first = account(), missing = account("missing"), disabled = account("disabled", enabled: false)
        var reserve = window(reset: nil); reserve.group = "reserve"
        let result = model([first, missing, disabled], [first.id: reading([window(reset: nil), reserve])])
        XCTAssertTrue(result.events.isEmpty)
        XCTAssertEqual(result.missingAccounts, 1)
        XCTAssertEqual(result.missingWindows, 1)
        XCTAssertEqual(result.missingLabel, "1 个账号、1 项额度未提供日期")
    }

    func testResetCardsAndCreditsAreNotQuotaResetEvents() {
        let first = account()
        var value = reading([])
        value.credits = 100
        value.resetCardsAvailable = 1
        value.resetCards = [ResetCard(status: "available", expiresAt: now.addingTimeInterval(3600))]
        let result = model([first], [first.id: value])
        XCTAssertTrue(result.events.isEmpty)
        XCTAssertEqual(result.missingAccounts, 1)
    }

    func testInvalidDatesAreNotPlacedOnCalendar() {
        let first = account()
        let dates = [Date(timeIntervalSince1970: -1), Date(timeIntervalSince1970: .infinity),
                     Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: 253_402_300_800)]
        let result = model([first], [first.id: reading(dates.enumerated().map { window("\($0.offset)", reset: $0.element) })])
        XCTAssertTrue(result.events.isEmpty)
        XCTAssertEqual(result.missingWindows, dates.count)
    }

    func testExpiredResetDoesNotClaimResetSucceededOrPredictAnotherCycle() {
        let first = account()
        let result = model([first], [first.id: reading([window(reset: now)])])
        XCTAssertEqual(result.events.count, 1)
        XCTAssertEqual(result.events.first?.status, .expired)
        XCTAssertEqual(result.events.first?.status.label, "已过期")
        XCTAssertEqual(result.events.first?.resetsAt, now)
        XCTAssertEqual(result.summary(in: result.events), "本月 1 项重置")
    }

    func testAuthenticationAndSourceFreshnessCannotBeRenewedByReadingCache() {
        let first = account()
        for status in [ReadingStatus.stale, .needsAuth, .unavailable, .notConfigured, .unsupported] {
            let result = model([first], [first.id: reading([window(reset: now.addingTimeInterval(3600))], status: status)])
            XCTAssertEqual(result.events.first?.status, .stale)
        }
        var value = reading([window(reset: now.addingTimeInterval(3600))])
        value.sourceCollectedAtPresent = true
        XCTAssertEqual(model([first], [first.id: value]).events.first?.status, .stale)
        value.sourceCollectedAt = now.addingTimeInterval(-121)
        XCTAssertEqual(model([first], [first.id: value]).events.first?.status, .stale)
        value.sourceCollectedAt = now
        XCTAssertEqual(model([first], [first.id: value]).events.first?.status, .scheduled)
        XCTAssertEqual(model([first], [first.id: value], at: now.addingTimeInterval(121)).events.first?.status, .stale)
        value.sourceCollectedAt = now.addingTimeInterval(61)
        XCTAssertEqual(model([first], [first.id: value]).events.first?.status, .stale)
    }

    func testOneInstantMovesBetweenCivilDaysAcrossTimeZones() {
        let first = account(), instant = date("2026-10-16T00:30:00Z")
        let result = model([first], [first.id: reading([window(reset: instant)])])
        let sg = calendar(), la = calendar("America/Los_Angeles")
        XCTAssertEqual(sg.component(.day, from: instant), 16)
        XCTAssertEqual(la.component(.day, from: instant), 15)
        XCTAssertEqual(result.events(on: date("2026-10-16T04:00:00Z"), calendar: sg).count, 1)
        XCTAssertTrue(result.events(on: date("2026-10-16T19:00:00Z"), calendar: la).isEmpty)
        XCTAssertEqual(result.events(on: date("2026-10-15T19:00:00Z"), calendar: la).count, 1)
    }

    func testMonthSummaryUsesSelectedTimeZoneAndExcludesNextMonthBoundary() {
        let first = account(), reset = date("2026-11-01T00:00:00Z")
        let result = model([first], [first.id: reading([window(reset: reset)])])
        XCTAssertTrue(result.events(inMonth: now, calendar: calendar("UTC")).isEmpty)
        XCTAssertEqual(result.events(inMonth: now, calendar: calendar("America/Los_Angeles")).count, 1)
    }

    func testMonthGridAlwaysHasSixMondayFirstWeeksIncludingLeapDay() {
        let cal = calendar()
        let days = ResetCalendarDates.monthDays(containing: date("2024-02-15T12:00:00Z"), calendar: cal)
        XCTAssertEqual(days.count, 42)
        XCTAssertEqual(cal.component(.weekday, from: days[0]), 2)
        XCTAssertEqual(days.filter { cal.component(.month, from: $0) == 2 }.count, 29)
        XCTAssertEqual(Set(days).count, 42)
    }

    func testGridGroupingIncludesOnlyVisibleDaysWithCalendarBoundariesAndDailyOrder() throws {
        for zone in ["Asia/Singapore", "America/Los_Angeles", "Pacific/Auckland"] {
            let cal = calendar(zone)
            // Cover both DST transitions, as well as grids with leading and trailing month days.
            for month in ["2026-02-15T12:00:00Z", "2026-03-15T12:00:00Z", "2026-10-15T12:00:00Z",
                          "2026-11-15T12:00:00Z", "2021-10-15T12:00:00Z"] {
                let selected = date(month)
                let days = ResetCalendarDates.monthDays(containing: selected, calendar: cal)
                let start = try XCTUnwrap(days.first)
                let last = try XCTUnwrap(days.last)
                let end = try XCTUnwrap(cal.date(byAdding: .day, value: 1, to: last))
                let resets = [start.addingTimeInterval(-1), start, start.addingTimeInterval(1),
                              days[20].addingTimeInterval(3600), last, end.addingTimeInterval(-1), end,
                              start.addingTimeInterval(-366 * 86_400), end.addingTimeInterval(366 * 86_400)]
                let first = account(), second = account("second@example.test")
                let windows = resets.enumerated().map { window("reset-\($0.offset)", reset: $0.element) }
                let result = model([second, first], [first.id: reading(windows), second.id: reading(windows)])

                let grouped = result.eventsByDay(inGrid: days, calendar: cal)

                XCTAssertTrue(Set(grouped.keys).isSubset(of: Set(days)), "\(zone), \(month)")
                XCTAssertEqual(grouped.values.reduce(0) { $0 + $1.count }, 10, "\(zone), \(month)")
                XCTAssertEqual(grouped[start]?.count, 4)
                XCTAssertEqual(grouped[last]?.count, 4)
                for day in days {
                    XCTAssertEqual(grouped[day] ?? [], result.events(on: day, calendar: cal), "\(zone), \(day)")
                }
                XCTAssertTrue(grouped.keys.contains { !cal.isDate($0, equalTo: selected, toGranularity: .month) },
                              "Adjacent-month grid days must retain their events.")
                XCTAssertEqual(result.events.count, resets.count * 2, "Grid grouping must not trim model history.")
            }
        }
    }

    func testEmptyGridDoesNotGroupHistory() {
        let first = account()
        let result = model([first], [first.id: reading([window(reset: now)])])
        XCTAssertTrue(result.eventsByDay(inGrid: [], calendar: calendar()).isEmpty)
    }

    func testDSTMonthsKeepEveryLocalDayExactlyOnce() {
        let cal = calendar("America/Los_Angeles")
        for instant in ["2026-03-15T12:00:00Z", "2026-11-15T12:00:00Z"] {
            let days = ResetCalendarDates.monthDays(containing: date(instant), calendar: cal)
            XCTAssertEqual(days.count, 42)
            for index in 1..<days.count {
                XCTAssertEqual(cal.dateComponents([.day], from: days[index - 1], to: days[index]).day, 1)
                XCTAssertEqual(cal.component(.hour, from: days[index]), 0)
            }
            XCTAssertTrue(zip(days, days.dropFirst()).contains { $1.timeIntervalSince($0) != 86_400 })
        }
    }

    func testMonthNavigationClampsDayAndCrossesYear() {
        let cal = calendar("UTC")
        let feb = ResetCalendarDates.movingMonth(date("2024-01-31T12:00:00Z"), by: 1, calendar: cal)
        XCTAssertEqual(cal.component(.month, from: feb), 2)
        XCTAssertEqual(cal.component(.day, from: feb), 29)
        let previous = ResetCalendarDates.movingMonth(now, by: -10, calendar: cal)
        XCTAssertEqual(cal.component(.year, from: previous), 2025)
        XCTAssertEqual(cal.component(.month, from: previous), 12)
    }

    func testFreshRefreshReplacesOldDateWithoutKeepingPhantomEvents() {
        let first = account(), reset = now.addingTimeInterval(3600)
        var value = reading([window(reset: reset)])
        let old = model([first], [first.id: value], at: now.addingTimeInterval(121))
        XCTAssertEqual(old.events.first?.status, .stale)
        value.windows[0].resetsAt = reset.addingTimeInterval(86_400 * 7)
        value.lastSuccessAt = now.addingTimeInterval(121)
        let updated = model([first], [first.id: value], at: now.addingTimeInterval(121))
        XCTAssertEqual(updated.events.count, 1)
        XCTAssertEqual(updated.events.first?.status, .scheduled)
        XCTAssertNotEqual(updated.events.first?.id, old.events.first?.id)
        XCTAssertFalse(updated.events.contains { $0.resetsAt == reset })
    }

    func testMonthlySummaryCountsPastAndStaleResetsWithoutASecondStaleLabel() {
        let first = account()
        let past = window("weekly", reset: now)
        let future = window("daily", reset: now.addingTimeInterval(3_600))
        let result = model([first], [first.id: reading([past, future])])
        XCTAssertEqual(result.events.map(\.status), [.expired, .stale])
        XCTAssertEqual(result.summary(in: result.events), "本月 2 项重置")
        XCTAssertEqual(result.summary(in: []), "本月暂无已知重置")
        let scheduled = model([first], [first.id: reading([future])])
        XCTAssertEqual(scheduled.summary(in: scheduled.events), "本月 1 项重置")
    }

    func testHistoryRemainsWhenTheCurrentReadingHasNoWindowsAndLabelChangesDoNotDuplicate() {
        let first = account(), disabled = account("disabled", enabled: false)
        let past = now.addingTimeInterval(-3_600), future = now.addingTimeInterval(86_400)
        var history = ResetCalendarHistory()
        history.accounts[first.id] = .init(sourceSignature: AccountEmail.sourceSignature(first),
            pending: [QuotaResetRecord(id: "daily", label: "每日", group: "default", resetsAt: future)],
            archived: [QuotaResetRecord(id: "weekly", label: "旧标签", group: "default", resetsAt: past)])
        history.accounts[disabled.id] = history.accounts[first.id]
        var reading = self.reading([window("weekly", reset: past)])
        reading.windows[0].label = "新标签"
        reading.resetHistory = [QuotaResetRecord(id: "weekly", label: "服务端标签", group: "default", resetsAt: past)]
        let outage = AccountReading(status: .unavailable, checkedAt: now, detail: "暂时无法连接数据来源，请检查网络后重试。")
        let merged = ResetCalendarModel(accounts: [first], readings: [first.id: reading], history: history, now: now, identity: { $0.name })
        XCTAssertEqual(merged.events.count, 2)
        XCTAssertEqual(merged.events.first?.windowLabel, "新标签")
        XCTAssertEqual(merged.events.first?.status, .expired)
        XCTAssertEqual(merged.events.last?.status, .stale)
        let hidden = ResetCalendarModel(accounts: [first, disabled], readings: [first.id: outage], history: history, now: now, identity: { $0.name })
        XCTAssertEqual(hidden.events.map(\.resetsAt), [past, future])
        XCTAssertEqual(hidden.missingAccounts, 1)
        XCTAssertTrue(ResetCalendarModel(accounts: [disabled], readings: [:], history: history, now: now, identity: { $0.name }).events.isEmpty)
        XCTAssertFalse(history.accounts[disabled.id]?.archived.isEmpty ?? true)
    }

    func testStaleCalendarTimeUsesTildeAndRealObservationTime() {
        let first = account()
        var value = reading([window(reset: now.addingTimeInterval(3_600))])
        value.lastSuccessAt = now.addingTimeInterval(-30)
        value.sourceCollectedAt = now.addingTimeInterval(-180)
        let result = model([first], [first.id: value])
        let event = result.events[0]
        XCTAssertEqual(event.freshnessLevel, .stale)
        XCTAssertEqual(event.resetTime(calendar: calendar("UTC")), "~01:00")
        XCTAssertEqual(event.observationText(at: now, calendar: calendar("UTC")), "上次 10/14 23:57")
        XCTAssertNil(event.status.label)
    }

    func testFreshAndPastCalendarDatesKeepDistinctTemporalRendering() {
        let first = account()
        let fresh = model([first], [first.id: reading([window(reset: now.addingTimeInterval(3_600))])]).events[0]
        XCTAssertEqual(fresh.resetTime(calendar: calendar("UTC")), "01:00")
        XCTAssertNil(fresh.observationText(at: now, calendar: calendar("UTC")))
        let past = model([first], [first.id: reading([window(reset: now)], status: .stale)]).events[0]
        XCTAssertEqual(past.freshnessLevel, .stale, "Past-date presentation must not change the reading classification.")
        XCTAssertEqual(past.resetTime(calendar: calendar("UTC")), "00:00")
        XCTAssertEqual(past.status.label, "已过期")
        XCTAssertNil(past.observationText(at: now, calendar: calendar("UTC")))
    }

    func testRememberedCalendarUsesStoredObservationWithoutInventingMissingLegacyTime() {
        let first = account(), reset = now.addingTimeInterval(3_600)
        var history = ResetCalendarHistory()
        history.accounts[first.id] = .init(sourceSignature: AccountEmail.sourceSignature(first),
            lastObservedAt: now.addingTimeInterval(-600),
            pending: [QuotaResetRecord(id: "daily", label: "每日", group: "default", resetsAt: reset)])
        let result = ResetCalendarModel(accounts: [first], readings: [:], history: history, now: now, identity: { $0.name })
        XCTAssertEqual(result.events[0].resetTime(calendar: calendar("UTC")), "~01:00")
        XCTAssertEqual(result.events[0].observationText(at: now, calendar: calendar("UTC")), "上次 10/14 23:50")
        history.accounts[first.id]?.lastObservedAt = nil
        let legacy = ResetCalendarModel(accounts: [first], readings: [:], history: history, now: now, identity: { $0.name })
        XCTAssertEqual(legacy.events[0].resetTime(calendar: calendar("UTC")), "~01:00")
        XCTAssertNil(legacy.events[0].observationText(at: now, calendar: calendar("UTC")))
    }

    func testCalendarEligibleAndCodingOnlyFilterAccountsCleanly() {
        func make(_ id: String, _ service: String, product: String, category: String, eligible: Bool?) -> (AccountConfig, AccountReading) {
            let acc = AccountConfig(provider: .snapshot, name: id, method: .snapshotFile,
                                    location: "/synthetic.json", sourceAccountID: id, serviceLabel: service)
            var r = reading([window(id + "-w", reset: now.addingTimeInterval(3600))])
            r.product = product
            r.category = category
            r.calendarEligible = eligible
            return (acc, r)
        }
        let codex = make("codex-1", "Codex 1", product: "codex", category: "coding", eligible: true)
        let agy = make("antigravity-2", "Antigravity 2", product: "antigravity", category: "coding", eligible: true)
        let geminiWeb = make("gemini-web", "Gemini Web 1", product: "gemini-web", category: "chat", eligible: true)
        let today = make("today-cn", "TodayAI 中国版", product: "today-cn", category: "chat", eligible: true)
        let geminiAPI = make("gemini-api", "Gemini API", product: "gemini-api", category: "api", eligible: false)
        let hiddenChat = make("chatgpt-dots", "ChatGPT Dots", product: "chatgpt-dots", category: "chat", eligible: false)
        var emptyAPI = make("gemini-api-2", "Gemini API 2", product: "gemini-api", category: "api", eligible: false)
        emptyAPI.1.windows = []

        let accounts = [codex.0, agy.0, geminiWeb.0, today.0, geminiAPI.0, hiddenChat.0, emptyAPI.0]
        let readings = Dictionary(uniqueKeysWithValues: [codex, agy, geminiWeb, today, geminiAPI, hiddenChat, emptyAPI].map { ($0.0.id, $0.1) })

        let full = ResetCalendarModel(accounts: accounts, readings: readings, now: now, codingOnly: false, identity: { $0.name })
        XCTAssertEqual(Set(full.events.map(\.accountName)), ["codex-1", "antigravity-2", "gemini-web", "today-cn"])
        XCTAssertEqual(full.missingAccounts, 0, "calendarEligible == false accounts must not count as missing calendar accounts")

        let coding = ResetCalendarModel(accounts: accounts, readings: readings, now: now, codingOnly: true, identity: { $0.name })
        XCTAssertEqual(Set(coding.events.map(\.accountName)), ["codex-1", "antigravity-2"])
    }

    func testCalendarFiltersCombineForCurrentAndRememberedEventsWithoutGuessingUnknownCycles() {
        let first = account()
        let future = now.addingTimeInterval(18_000)
        let value = reading([
            QuotaWindow(id: "five_hour", label: "当前周期", remainingPercent: 42, resetsAt: future),
            QuotaWindow(id: "declared", label: "额度", remainingPercent: 42, resetsAt: future, startsAt: now),
            QuotaWindow(id: "weekly", label: "每周", remainingPercent: 42, resetsAt: future),
            QuotaWindow(id: "primary", label: "未分类窗口", remainingPercent: 42, resetsAt: future),
            QuotaWindow(id: "past-five", label: "5 小时重置", remainingPercent: 42, resetsAt: now),
            QuotaWindow(id: "past-week", label: "每周", remainingPercent: 42, resetsAt: now)
        ], status: .stale)
        var history = ResetCalendarHistory()
        history.accounts[first.id] = .init(sourceSignature: AccountEmail.sourceSignature(first), archived: [
            QuotaResetRecord(id: "old-five", label: "5-hour window", group: "default", resetsAt: now.addingTimeInterval(-60)),
            QuotaResetRecord(id: "old-unknown", label: "自定义周期", group: "default", resetsAt: now.addingTimeInterval(-60))
        ])
        let expectations: [(Bool, Bool, Set<String>)] = [
            (true, false, ["five_hour", "declared", "weekly", "primary", "past-five", "past-week", "old-five", "old-unknown"]),
            (false, false, ["weekly", "primary", "past-week", "old-unknown"]),
            (true, true, ["five_hour", "declared", "weekly", "primary"]),
            (false, true, ["weekly", "primary"])
        ]
        for (showFiveHour, hideExpired, expected) in expectations {
            let result = ResetCalendarModel(accounts: [first], readings: [first.id: value], history: history,
                now: now, showFiveHour: showFiveHour, hideExpired: hideExpired, identity: { $0.name })
            XCTAssertEqual(Set(result.events.map(\.id.windowID)), expected)
            XCTAssertEqual(result.summary(in: result.events), "本月 \(expected.count) 项重置")
            for zone in ["UTC", "Asia/Singapore", "America/Los_Angeles"] {
                let cal = calendar(zone)
                XCTAssertEqual(result.events(inMonth: now, calendar: cal).count, expected.count)
                let days = Set(result.events.map { cal.startOfDay(for: $0.resetsAt) })
                XCTAssertEqual(days.flatMap { result.events(on: $0, calendar: cal) }.count, expected.count)
            }
        }
    }

    func testFiveHourClassificationUsesDeclaredCyclesOrExplicitLabelsOnly() {
        for id in ["five_hour", "five-hour", "5h"] {
            XCTAssertTrue(ResetCalendarFilter.isFiveHour(id: id, label: "当前周期"))
        }
        for label in ["5 小时", "5小时额度", "5-hour window", "5 hours", "Claude/GPT 5 小时", "默认额度 5h 重置"] {
            XCTAssertTrue(ResetCalendarFilter.isFiveHour(id: "custom", label: label), label)
        }
        for label in ["15 小时", "25 小时", "5 小时以外", "每周", "预计 5 小时后重置", "模型 5h test"] {
            XCTAssertFalse(ResetCalendarFilter.isFiveHour(id: "primary", label: label), label)
        }
        XCTAssertFalse(ResetCalendarFilter.isFiveHour(id: "session", label: "当前周期"))
        XCTAssertTrue(ResetCalendarFilter.isFiveHour(id: "custom", label: "周期", startsAt: now, resetsAt: now.addingTimeInterval(18_000)))
        XCTAssertFalse(ResetCalendarFilter.isFiveHour(id: "five_hour", label: "5 小时", startsAt: now, resetsAt: now.addingTimeInterval(604_800)),
                       "A declared longer cycle takes precedence over a legacy name.")
    }

    func testExpiredFilterUsesInstantBoundaryAndKeepsMissingDatesHonest() {
        let first = account()
        let result = ResetCalendarModel(accounts: [first], readings: [first.id: reading([
            window("past", reset: now.addingTimeInterval(-1)), window("boundary", reset: now),
            window("future", reset: now.addingTimeInterval(1)), window("unknown", reset: nil)
        ])], now: now, showFiveHour: false, hideExpired: true, identity: { $0.name })
        XCTAssertEqual(result.events.map(\.id.windowID), ["future"])
        XCTAssertEqual(result.missingWindows, 1)
        XCTAssertEqual(result.summary(in: []), "本月暂无未过期重置")
    }

    func testDurationOnlyFiveHourHistoryRetainsItsClassificationAfterRolloverAndRestore() throws {
        let first = account()
        let reset = now.addingTimeInterval(3_600)
        let value = reading([QuotaWindow(id: "custom", label: "自定义周期", remainingPercent: 42,
            resetsAt: reset, startsAt: reset.addingTimeInterval(-18_000))])
        var history = ResetCalendarHistory()
        history.incorporate(account: first, previous: nil, next: value, at: now)
        let after = reset.addingTimeInterval(1)
        var next = AccountReading(status: .connected, checkedAt: after, lastSuccessAt: after,
            windows: [QuotaWindow(id: "custom", label: "自定义周期", remainingPercent: 100,
                resetsAt: reset.addingTimeInterval(18_000), startsAt: reset)])
        // Source history from older producers can omit the start of the same observed cycle.
        next.resetHistory = [QuotaResetRecord(id: "custom", label: "自定义周期", group: "default", resetsAt: reset)]
        history.incorporate(account: first, previous: value, next: next, at: after)
        let restored = try JSONDecoder().decode(ResetCalendarHistory.self, from: JSONEncoder().encode(history))
        let all = ResetCalendarModel(accounts: [first], readings: [:], history: restored, now: after, identity: { $0.name })
        XCTAssertEqual(all.events.count, 2)
        XCTAssertTrue(all.events.allSatisfy(\.fiveHour))
        let filtered = ResetCalendarModel(accounts: [first], readings: [:], history: restored, now: after,
            showFiveHour: false, identity: { $0.name })
        XCTAssertTrue(filtered.events.isEmpty)
    }

    func testSyncedHistoryKeepsKnownCycleStartUnlessIncomingRecordDeclaresAnotherStart() {
        let first = account(), reset = now.addingTimeInterval(-60)
        let start = reset.addingTimeInterval(-18_000)
        let original = QuotaResetRecord(id: "custom", label: "自定义周期", group: "default", resetsAt: reset, startsAt: start)
        var history = ResetCalendarHistory()
        history.mergeSynced([original], account: first, reading: nil, at: now)
        var incoming = QuotaResetRecord(id: "custom", label: "来源新标签", group: "default", resetsAt: reset)
        history.mergeSynced([incoming], account: first, reading: nil, at: now)
        let preserved = history.records(for: first, reading: nil)
        XCTAssertEqual(preserved.count, 1)
        XCTAssertEqual(preserved.first?.startsAt, start)
        XCTAssertEqual(preserved.first?.label, incoming.label)
        XCTAssertTrue(ResetCalendarModel(accounts: [first], readings: [:], history: history, now: now,
            showFiveHour: false, identity: { $0.name }).events.isEmpty)
        incoming.startsAt = reset.addingTimeInterval(-86_400)
        history.mergeSynced([incoming], account: first, reading: nil, at: now)
        XCTAssertEqual(history.records(for: first, reading: nil).first?.startsAt, incoming.startsAt)
        XCTAssertEqual(ResetCalendarModel(accounts: [first], readings: [:], history: history, now: now,
            showFiveHour: false, identity: { $0.name }).events.count, 1)
    }

    func testCurrentCycleUsesRememberedStartOnlyWhenCurrentReadingOmitsIt() throws {
        let first = account(), reset = now.addingTimeInterval(3_600)
        let original = reading([QuotaWindow(id: "custom", label: "自定义周期", remainingPercent: 42,
            resetsAt: reset, startsAt: reset.addingTimeInterval(-18_000))])
        var history = ResetCalendarHistory()
        history.incorporate(account: first, previous: nil, next: original, at: now)
        var current = original
        current.windows[0].startsAt = nil
        current.checkedAt = now.addingTimeInterval(60); current.lastSuccessAt = current.checkedAt
        history.incorporate(account: first, previous: original, next: current, at: current.checkedAt)
        history = try JSONDecoder().decode(ResetCalendarHistory.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(history.accounts[first.id]?.pending.count, 1)
        XCTAssertEqual(history.accounts[first.id]?.pending.first?.startsAt, original.windows[0].startsAt)
        let result = ResetCalendarModel(accounts: [first], readings: [first.id: current], history: history,
            now: current.checkedAt, showFiveHour: false, identity: { $0.name })
        XCTAssertTrue(result.events.isEmpty, "The current copy must not shadow its known five-hour cycle in history.")
        current.windows[0].startsAt = reset.addingTimeInterval(-604_800)
        let declaredLonger = ResetCalendarModel(accounts: [first], readings: [first.id: current], history: history,
            now: now, showFiveHour: false, identity: { $0.name })
        XCTAssertEqual(declaredLonger.events.count, 1, "The current declaration takes precedence over remembered metadata.")
        current.windows[0].startsAt = nil
        current.windows[0].resetsAt = reset.addingTimeInterval(60)
        let changedCycle = ResetCalendarModel(accounts: [first], readings: [first.id: current], history: history,
            now: now, showFiveHour: false, identity: { $0.name })
        XCTAssertEqual(changedCycle.events.count, 1, "A different reset instant must not borrow another cycle's declaration.")
    }

    func testElapsedPreviousReadingWithoutStartPreservesPendingCycleBeforeArchiving() throws {
        for offset: TimeInterval in [0, 1] {
            let first = account(), reset = now.addingTimeInterval(3_600)
            let original = reading([QuotaWindow(id: "custom", label: "自定义周期", remainingPercent: 42,
                resetsAt: reset, startsAt: reset.addingTimeInterval(-18_000))])
            var history = ResetCalendarHistory()
            history.incorporate(account: first, previous: nil, next: original, at: now)
            var previous = original
            previous.windows[0].startsAt = nil
            previous.checkedAt = now.addingTimeInterval(60); previous.lastSuccessAt = previous.checkedAt
            let after = reset.addingTimeInterval(offset)
            let failed = AccountReading(status: .unavailable, checkedAt: after)
            history.incorporate(account: first, previous: previous, next: failed, at: after)
            let restored = try JSONDecoder().decode(ResetCalendarHistory.self, from: JSONEncoder().encode(history))
            XCTAssertTrue(restored.accounts[first.id]?.pending.isEmpty == true)
            XCTAssertEqual(restored.accounts[first.id]?.archived.count, 1)
            XCTAssertEqual(restored.accounts[first.id]?.archived.first?.startsAt, original.windows[0].startsAt)
            let all = ResetCalendarModel(accounts: [first], readings: [:], history: restored, now: after, identity: { $0.name })
            XCTAssertEqual(all.events.count, 1)
            XCTAssertTrue(all.events.allSatisfy(\.fiveHour))
            XCTAssertTrue(ResetCalendarModel(accounts: [first], readings: [:], history: restored, now: after,
                showFiveHour: false, identity: { $0.name }).events.isEmpty)
        }
    }

    @MainActor
    func testCalendarFiltersMigratePersistAndStayIsolatedAcrossDemoAndProfiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CalendarFilters-" + UUID().uuidString)
        let suite = "TokenBarTests.CalendarFilters." + UUID().uuidString
        let otherSuite = suite + ".Other"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let otherDefaults = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            otherDefaults.removePersistentDomain(forName: otherSuite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer { store.stop() }
        XCTAssertTrue(store.calendarShowFiveHour, "Legacy settings keep every known reset visible.")
        XCTAssertFalse(store.calendarHideExpired)
        store.setCalendarShowFiveHour(false)
        store.setCalendarHideExpired(true)
        let first = account()
        store.accounts = [first]
        store.readings = [first.id: reading([QuotaWindow(id: "five_hour", label: "5 小时", remainingPercent: 42, resetsAt: now)])]
        XCTAssertEqual(store.calendarModel(at: now).events.count, 1,
                       "Analysis consumers keep the full history regardless of calendar-only preferences.")
        XCTAssertTrue(store.calendarModel(at: now, showFiveHour: store.calendarShowFiveHour,
                                         hideExpired: store.calendarHideExpired).events.isEmpty)
        let restored = AppStore(directory: root, startTimers: false, defaults: defaults)
        defer { restored.stop() }
        XCTAssertFalse(restored.calendarShowFiveHour)
        XCTAssertTrue(restored.calendarHideExpired)
        store.loadDemo()
        store.setCalendarShowFiveHour(true)
        store.setCalendarHideExpired(false)
        store.exitDemo()
        XCTAssertFalse(store.calendarShowFiveHour)
        XCTAssertTrue(store.calendarHideExpired)
        await store.switchProfile(to: StoreProfile(directory: root.appendingPathComponent("other"), defaults: otherDefaults))
        XCTAssertTrue(store.calendarShowFiveHour)
        XCTAssertFalse(store.calendarHideExpired)
        await store.switchProfile(to: StoreProfile(directory: root, defaults: defaults))
        XCTAssertFalse(store.calendarShowFiveHour)
        XCTAssertTrue(store.calendarHideExpired)
    }
}
