import Foundation
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

/// Run with scripts/perf-baseline.sh. Times exclude fixture creation, warmup and file accounting.
/// Write counts are atomic file replacements, bytes are logical payload bytes, not device I/O.
final class PerformanceBaselineTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKENBAR_PERF"] == "1", "Opt-in performance baseline")
    }

    private var iterations: Int {
        min(100, max(5, Int(ProcessInfo.processInfo.environment["TOKENBAR_PERF_ITERATIONS"] ?? "21") ?? 21))
    }

    // Keep both calls opaque to the repeated-read loop in optimized builds.
    @inline(never) private func currentObservationTime(_ reading: AccountReading) -> Date? {
        reading.observationTime
    }

    @inline(never) private func allocatingObservationTime(_ reading: AccountReading) -> Date? {
        guard let success = reading.lastSuccessAt else { return nil }
        return ([success] + [reading.sourceCollectedAt].compactMap { $0 }
            + (reading.usageMetrics ?? []).map(\.observedAt)).min()
    }

    @MainActor
    func testRepeatedObservationTimeReadsAvoidArrayConstructionCost() async throws {
        let now = Date(timeIntervalSince1970: 1_793_145_600)
        let readings = (0..<30).map { account in
            AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                sourceCollectedAt: now.addingTimeInterval(-1),
                usageMetrics: (0..<20).map { index in
                    UsageMetric(id: "metric-\(index)", label: "用量", value: 1, unit: "requests",
                        startsAt: now.addingTimeInterval(-3600), endsAt: now,
                        observedAt: now.addingTimeInterval(-Double(account + index + 2)))
                })
        }
        func batch(allocating: Bool) -> Double {
            var checksum = 0.0
            for _ in 0..<1000 {
                for reading in readings {
                    let time = allocating ? allocatingObservationTime(reading) : currentObservationTime(reading)
                    checksum += time!.timeIntervalSince(now)
                }
            }
            return checksum
        }
        let expected = batch(allocating: true)
        XCTAssertEqual(batch(allocating: false), expected)
        var currentSamples: [Double] = [], allocatingSamples: [Double] = []
        func sample(allocating: Bool) -> Double {
            let start = ProcessInfo.processInfo.systemUptime
            let checksum = batch(allocating: allocating)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertEqual(checksum, expected)
            return elapsed
        }
        // Alternate order and compare medians on the same machine, avoiding an absolute time budget.
        for index in 0..<iterations {
            if index.isMultiple(of: 2) {
                currentSamples.append(sample(allocating: false)); allocatingSamples.append(sample(allocating: true))
            } else {
                allocatingSamples.append(sample(allocating: true)); currentSamples.append(sample(allocating: false))
            }
        }
        let current = currentSamples.sorted()[iterations / 2]
        let allocating = allocatingSamples.sorted()[iterations / 2]
        print("PERF_OBSERVATION currentMedianMs=\(current * 1000) allocatingMedianMs=\(allocating * 1000) ratio=\(current / allocating)")
        XCTAssertLessThan(current / allocating, 0.8, "Repeated observations must avoid the array-building baseline cost")
        try await measure("observation_time_30x20x1000") { XCTAssertEqual(batch(allocating: false), expected) }
    }

    @MainActor
    private func measure(_ name: String, root: URL? = nil, operation: () async throws -> Void) async throws {
        try await operation()
        var samples: [Double] = []
        var bytes = 0, writes = 0
        for _ in 0..<iterations {
            let before = try root.map(files) ?? [:]
            let started = ProcessInfo.processInfo.systemUptime
            try await operation()
            samples.append((ProcessInfo.processInfo.systemUptime - started) * 1_000)
            let after = try root.map(files) ?? [:]
            for (path, file) in after where before[path] != file {
                bytes += file.bytes; writes += 1
            }
        }
        samples.sort()
        let median = (samples[(samples.count - 1) / 2] + samples[samples.count / 2]) / 2
        let p95 = samples[Int(ceil(Double(samples.count) * 0.95)) - 1]
        print("PERF name=\(name) iterations=\(iterations) medianMs=\(String(format: "%.3f", median)) p95Ms=\(String(format: "%.3f", p95)) bytesWritten=\(bytes) writes=\(writes)")
    }

    private struct FileStamp: Equatable {
        let inode: UInt64
        let modified: Date
        let bytes: Int
    }

    private func files(_ root: URL) throws -> [String: FileStamp] {
        let urls = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var result: [String: FileStamp] = [:]
        while let url = urls?.nextObject() as? URL {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let values = try FileManager.default.attributesOfItem(atPath: url.path)
            result[url.path] = FileStamp(inode: (values[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                modified: values[.modificationDate] as? Date ?? .distantPast,
                bytes: (values[.size] as? NSNumber)?.intValue ?? 0)
        }
        return result
    }

    @MainActor
    func testJSONQuotaParsing() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        print("PERF_FIXTURE accounts=30 providers=3 windowsPerAccount=1 pointsPerWindow=512 jsonBytes=\(fixture.document.count) transport=snapshotURL_fakeHTTP")
        let object = try JSONSerialization.jsonObject(with: fixture.document) as! [String: Any]
        let rows = object["accounts"] as! [[String: Any]]
        let trend = (rows[0]["windows"] as! [[String: Any]])[0]["usageTrend"]
        let dates = (trend as! [String: Any])["balancePoints"] as! [[String: Any]]
        let stamps = dates.map { $0["at"] }
        try await measure("quota_instants_30x512") {
            var count = 0
            for _ in 0..<30 { for stamp in stamps { if QuotaUsageTrend.instant(stamp) != nil { count += 1 } } }
            XCTAssertEqual(count, 30 * 512)
        }
        try await measure("quota_json_object_30x512") {
            let root = try ProviderClient.object(fixture.document)
            XCTAssertEqual((root["accounts"] as? [Any])?.count, 30)
        }
        try await measure("quota_parse_object_30x512") {
            XCTAssertEqual(try SnapshotCatalog.parse(object: object, source: "synthetic-perf", at: fixture.now).entries.count, 30)
        }
        try await measure("quota_trend_parse_30x512") {
            for _ in 0..<30 { XCTAssertEqual(QuotaUsageTrend.parse(trend)?.balancePoints.count, 512) }
        }
        try await measure("quota_parse_30x512") {
            let catalog = try SnapshotCatalog.parse(fixture.document, source: "synthetic-perf", at: fixture.now)
            XCTAssertEqual(catalog.entries.count, 30)
            XCTAssertTrue(catalog.entries.allSatisfy { $0.reading.windows.first?.usageTrend?.balancePoints.count == 512 })
        }
    }

    @MainActor
    func testMenuReadingCacheEncodeDecode() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        // Menu copies intentionally omit trends; measure the same compact representation the app saves.
        var cache: [String: MenuReadingCache] = [:]
        for account in fixture.accounts {
            var reading = try XCTUnwrap(fixture.readings[account.id])
            let window = try XCTUnwrap(reading.windows.first)
            reading.windows = (0..<3).map { index in
                var copy = window; copy.id = "window-\(index)"; return copy
            }
            let menu = MenuReadingCache(account: account, reading: reading)
            XCTAssertTrue(menu.reading.windows.allSatisfy { $0.usageTrend == nil })
            cache[account.id.uuidString] = menu
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(cache)
        print("PERF_FIXTURE menuCacheBytes=\(data.count) menuWindowsPerAccount=3 pointsPerWindow=0 persisted=false")
        try await measure("menu_cache_encode_30x3x512") {
            XCTAssertEqual(try encoder.encode(cache).count, data.count)
        }
        try await measure("menu_cache_decode_30x3x512") {
            XCTAssertEqual(try JSONDecoder().decode([String: MenuReadingCache].self, from: data).count, 30)
        }
    }

    @MainActor
    func testPersistence() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store()
        defer { store.stop() }
        let cache = fixture.accounts.reduce(into: [String: ReadingCache]()) { result, account in
            let reading = fixture.readings[account.id]!
            result[account.id.uuidString] = ReadingCache(sourceSignature: AccountEmail.sourceSignature(account),
                reading: reading, menu: MenuReadingCache(account: account, reading: reading))
        }
        try store.persistence.save(cache, to: ReadingCache.file)
        let size = try Data(contentsOf: fixture.state.appendingPathComponent(ReadingCache.file.name)).count
        print("PERF_FIXTURE readingCacheBytes=\(size) maximumBytes=\(ReadingCache.file.maximumBytes)")
        try await measure("reading_persist_unchanged", root: fixture.state) {
            XCTAssertFalse(try store.persistence.save(cache, to: ReadingCache.file))
        }
        var changed = cache
        var alternate = false
        try await measure("reading_persist_changed", root: fixture.state) {
            alternate.toggle()
            changed[fixture.accounts[0].id.uuidString]?.reading?.credits = alternate ? 1 : 2
            XCTAssertTrue(try store.persistence.save(changed, to: ReadingCache.file))
        }
    }

    @MainActor
    func testResetCalendarAndTrend() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let calendar = ResetCalendarDates.calendar(timeZone: TimeZone(secondsFromGMT: 0)!)
        try await measure("reset_calendar_30") {
            let model = ResetCalendarModel(accounts: fixture.accounts, readings: fixture.readings,
                now: fixture.now, identity: { _ in "Synthetic" })
            let days = ResetCalendarDates.monthDays(containing: fixture.now, calendar: calendar)
            XCTAssertEqual(days.count, 42)
            XCTAssertEqual(model.events.count, 30)
            XCTAssertEqual(days.flatMap { model.events(on: $0, calendar: calendar) }.count, 30)
        }
        try await measure("trend_analysis_30x512") {
            for reading in fixture.readings.values {
                let window = try XCTUnwrap(reading.windows.first)
                let trend = try XCTUnwrap(window.usageTrend)
                let analysis = trend.analysis(window: window, reading: reading, now: fixture.now)
                XCTAssertEqual(analysis.points.count, 512)
                XCTAssertNotNil(analysis.forecast)
            }
        }
    }

    @MainActor
    func testCollapsedForecastRedrawsReuseThirtyAccountAnalyses() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        store.readings = fixture.readings
        store.now = fixture.now
        func renderForecasts() {
            let readings = store.readings
            for account in fixture.accounts {
                XCTAssertNotNil(store.dashboardForecastCache.forecast(accountID: account.id,
                    reading: readings[account.id]!, now: store.now))
            }
        }
        renderForecasts()
        XCTAssertEqual(store.dashboardForecastCache.analysisCount, 30)
        try await measure("dashboard_forecast_cached_30x512") { renderForecasts() }
        for tick in 1...119 {
            store.now = fixture.now.addingTimeInterval(Double(tick))
            renderForecasts()
        }
        XCTAssertEqual(store.dashboardForecastCache.analysisCount, 30,
            "Redraws and clock ticks must not rescan the 30 x 512 history points.")
        let id = fixture.accounts[0].id
        var changed = fixture.readings[id]!
        changed.windows[0].resetsAt = fixture.now.addingTimeInterval(60)
        store.readings[id] = changed
        store.now = fixture.now
        XCTAssertNil(store.dashboardForecastCache.forecast(accountID: id, reading: changed, now: store.now))
        for account in fixture.accounts.dropFirst() {
            XCTAssertNotNil(store.dashboardForecastCache.forecast(accountID: account.id,
                reading: store.readings[account.id]!, now: store.now.addingTimeInterval(119)))
        }
        XCTAssertEqual(store.dashboardForecastCache.analysisCount, 31,
            "Updating one account must preserve the other 29 cached analyses.")
    }

    @MainActor
    func testDashboardAndPresenter() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        store.readings = fixture.readings
        store.menuBarPresenter.rememberMenuReadings()
        store.menuQuotaSelection = Set(store.menuBarPresenter.availableMenuMetrics.map(\.id))
        store.now = fixture.now
        try await measure("dashboard_model_30") {
            XCTAssertEqual(store.dashboardAccountList.count(for: .all), 30)
        }
        try await measure("menu_presenter_30_selected") {
            XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.isEmpty)
        }
    }

    @MainActor
    func testNoticeEvaluation() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        var preferences = NoticePreferences()
        preferences.quietEnd = preferences.quietStart
        preferences.lowBalance = true; preferences.newCycle = true
        preferences.resetCardExpiry = true; preferences.needsLogin = true
        store.storeInsights.updateNoticePreferences(preferences)
        var state = QuotaInsightState()
        try await measure("insight_evaluation_30") {
            state.update(accounts: fixture.accounts, readings: fixture.readings,
                preferences: store.insightPreferences, now: fixture.now)
            XCTAssertEqual(state.identities.count, 30)
        }
        try await measure("notice_evaluation_30", root: fixture.state) {
            XCTAssertNil(store.noticeCenter.takeNext(accounts: fixture.accounts, readings: fixture.readings,
                insightState: state, insightPreferences: store.insightPreferences, now: fixture.now,
                timeZone: TimeZone(secondsFromGMT: 0)!, identity: { _ in "Synthetic" }))
        }
    }

    @MainActor
    func testWidgetProjectionAndPublish() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        store.readings = fixture.readings; store.menuBarPresenter.rememberMenuReadings(); store.now = fixture.now
        try await measure("widget_projection_30") {
            XCTAssertFalse(try XCTUnwrap(store.widgetSnapshot(at: fixture.now)).accounts.isEmpty)
        }
        let snapshot = try XCTUnwrap(store.widgetSnapshot(at: fixture.now))
        try await measure("widget_atomic_write", root: fixture.root) {
            try TokenBarWidgetSnapshotStore.write(snapshot, directory: fixture.widget)
        }
    }

    @MainActor
    func testRefreshMetadataWritesDoNotDeepCompareThirtyCachedHistories() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        // NaN in an unrelated field makes an accidental AccountReading deep
        // equality observable even when all 512 historical points are unchanged.
        store.readings = fixture.readings.mapValues { original in
            var value = original; value.credits = .nan; value.email = "synthetic@example.invalid"; return value
        }
        store.now = fixture.now
        func render() {
            for account in fixture.accounts {
                XCTAssertNotNil(store.dashboardForecastCache.forecast(accountID: account.id,
                    reading: store.readings[account.id]!, now: fixture.now))
            }
        }
        render()
        XCTAssertEqual(store.dashboardForecastCache.analysisCount, 30)
        var checkedMetadata = false
        store.beforeRefresh = {
            render()
            XCTAssertEqual(store.dashboardForecastCache.analysisCount, 30,
                "The real refresh's menu/email writes must preserve all cached reading analyses")
            checkedMetadata = true
        }
        await store.refreshScheduler.refresh()
        XCTAssertTrue(checkedMetadata)
        XCTAssertEqual(store.readings.count, 30)
        XCTAssertTrue(store.issues.isEmpty)
    }

    @MainActor
    func testFullRefreshRound() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        let publication = Publication(directory: fixture.widget)
        store.onWidgetSnapshotChange = { publication.submit($0) }
        await store.refreshScheduler.refresh()
        XCTAssertEqual(store.readings.count, 30)
        XCTAssertTrue(store.issues.isEmpty)
        let initialRequests = await fixture.probe.count
        func renderForecasts() {
            for account in fixture.accounts {
                XCTAssertNotNil(store.dashboardForecastCache.forecast(accountID: account.id,
                    reading: store.readings[account.id]!, now: fixture.now))
            }
        }
        renderForecasts()
        try await measure("refresh_unchanged_30x512", root: fixture.root) {
            renderForecasts()
            await store.refreshScheduler.refresh(bypassBackoff: false)
            XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.isEmpty)
            XCTAssertTrue(store.issues.isEmpty)
            XCTAssertNil(publication.error)
        }
        let unchangedRequests = await fixture.probe.count - initialRequests
        XCTAssertEqual(unchangedRequests, 30 * (iterations + 1))
        print("PERF_REQUESTS name=refresh_unchanged requestsPerRound=30 measuredAndWarmupRequests=\(unchangedRequests)")
        try await measure("refresh_changed_30x512", root: fixture.root) {
            renderForecasts()
            await fixture.probe.toggle()
            await store.refreshScheduler.refresh(bypassBackoff: false)
            XCTAssertFalse(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle.isEmpty)
            XCTAssertTrue(store.issues.isEmpty)
            XCTAssertNil(publication.error)
        }
    }

    @MainActor
    func testHiddenAndVisibleHourModels() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = fixture.store(); defer { store.stop() }
        // Use direct connections for this model; the other benchmarks retain fake HTTPS snapshots.
        store.accounts = fixture.accounts.enumerated().map { index, account in
            var next = account
            next.provider = [.codex, .claude, .grok][index % 3]
            next.method = next.provider == .grok ? .grokCLI : .localFile
            return next
        }
        for visible in [false, true] {
            store.refreshScheduler.setVisibility(panel: visible, refreshIfNeeded: false)
            let interval = try XCTUnwrap(store.accounts.filter(\.enabled).map {
                store.refreshScheduler.pollingInterval(for: $0)
            }.max())
            XCTAssertEqual(interval, visible ? 10 : 60)
            let lead = WidgetSnapshotPublisher.leaseRenewalLeadTime(pollInterval: interval)
            let rounds = Int(3_600 / interval)
            let visibility = visible ? "visible" : "hidden"
            for advances in [false, true] {
                store.readings = fixture.readings; store.menuBarPresenter.rememberMenuReadings(); store.now = fixture.now
                var decision = WidgetSnapshotPublisher.shouldPublish(try XCTUnwrap(store.widgetSnapshot(at: fixture.now)),
                    previousDigests: nil, previousEarliestFreshUntil: nil, at: fixture.now, leadTime: lead)
                var widgetWrites = 0, widgetBytes = 0, readingBytes = 0
                var state = QuotaInsightState()
                state.update(accounts: store.accounts, readings: store.readings, preferences: store.insightPreferences, now: fixture.now)
                let initialState = state
                for tick in 1...rounds {
                    let date = fixture.now.addingTimeInterval(Double(tick) * interval)
                    store.now = date
                    if advances {
                        store.readings = fixture.readings.mapValues { reading in
                            var next = reading
                            next.checkedAt = date; next.lastSuccessAt = date; next.sourceCollectedAt = date
                            return next
                        }
                        store.menuBarPresenter.rememberMenuReadings()
                        if tick == 1 || tick == rounds {
                            XCTAssertTrue(store.storePersistence.persistReadings())
                            let size = try Data(contentsOf: fixture.state.appendingPathComponent(ReadingCache.file.name)).count
                            if tick == 1 { readingBytes = size } else { XCTAssertEqual(size, readingBytes) }
                        }
                    }
                    state.update(accounts: store.accounts, readings: store.readings, preferences: store.insightPreferences, now: date)
                    let snapshot = try XCTUnwrap(store.widgetSnapshot(at: date))
                    let next = WidgetSnapshotPublisher.shouldPublish(snapshot, previousDigests: decision.digests,
                        previousEarliestFreshUntil: decision.earliestFreshUntil, at: date, leadTime: lead)
                    if next.publish {
                        widgetWrites += 1; widgetBytes += try JSONEncoder().encode(snapshot).count
                        decision = next
                    }
                }
                XCTAssertEqual(state, initialState, "This stable fixture should not add insight-file writes")
                let readingWrites = advances ? rounds : 0
                if advances { XCTAssertEqual(widgetWrites, visible ? 45 : 60) }
                let name = visibility + (advances ? "_hour_fresh_observations" : "_first_hour_fixed_source")
                print("PERF_MODEL name=\(name) seconds=3600 pollSeconds=\(Int(interval)) rounds=\(rounds) providerRequests=\(rounds * fixture.accounts.count) clockTicks=240 readingWrites=\(readingWrites) widgetWrites=\(widgetWrites) writes=\(readingWrites + widgetWrites) bytesWritten=\(readingWrites * readingBytes + widgetBytes) evidence=RefreshScheduler.pollingInterval,WidgetSnapshotPublisher.shouldPublish scope=awake_\(visibility)_direct_sources_no_sleep_no_errors_no_startup_no_UserDefaults_physical_IO")
                if !advances {
                    var steadyWrites = 0
                    for tick in (rounds + 1)...(rounds * 2) {
                        let date = fixture.now.addingTimeInterval(Double(tick) * interval)
                        let next = WidgetSnapshotPublisher.shouldPublish(try XCTUnwrap(store.widgetSnapshot(at: date)),
                            previousDigests: decision.digests, previousEarliestFreshUntil: decision.earliestFreshUntil,
                            at: date, leadTime: lead)
                        if next.publish { steadyWrites += 1; decision = next }
                    }
                    XCTAssertEqual(steadyWrites, 0)
                    print("PERF_MODEL name=\(visibility)_steady_hour_already_stale seconds=3600 pollSeconds=\(Int(interval)) rounds=\(rounds) providerRequests=\(rounds * store.accounts.count) widgetWrites=\(steadyWrites) writes=\(steadyWrites) bytesWritten=0 evidence=RefreshScheduler.pollingInterval,WidgetSnapshotPublisher.shouldPublish scope=awake_\(visibility)_direct_sources_identical_old_source_timestamps_after_initial_stale_transition_no_UserDefaults_physical_IO")
                }
            }
        }
    }

    @MainActor
    private final class Publication {
        let directory: URL
        var previous: [WidgetSnapshotPublisher.AccountDigest]?
        var freshUntil: Date?
        var error: Error?
        init(directory: URL) { self.directory = directory }
        func submit(_ snapshot: TokenBarWidgetSnapshot) {
            let next = WidgetSnapshotPublisher.shouldPublish(snapshot, previousDigests: previous,
                previousEarliestFreshUntil: freshUntil, at: snapshot.generatedAt)
            guard next.publish else { return }
            do {
                // Synchronous temp-directory seam includes file completion; no WidgetCenter wakeup.
                try TokenBarWidgetSnapshotStore.write(snapshot, directory: directory)
                previous = next.digests; freshUntil = next.earliestFreshUntil
            } catch { self.error = error }
        }
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar.Perf." + UUID().uuidString)
        var state: URL { root.appendingPathComponent("state") }
        var widget: URL { root.appendingPathComponent("widget") }
        let suite = "TokenBar.Perf." + UUID().uuidString
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let accounts: [AccountConfig]
        let document: Data
        let readings: [UUID: AccountReading]
        let probe: Probe

        init() throws {
            let services = ["Codex", "Claude Code", "Grok Build"]
            let products = ["codex", "claude", "grok"]
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let stamp = formatter.string(from: now)
            var points: [[String: Any]] = []
            for index in 0..<512 {
                let at = now.addingTimeInterval(Double(index - 511) * 7)
                let remaining = 80.0 - Double(index) * 5.0 / 511.0
                points.append(["at": formatter.string(from: at), "remaining": remaining, "connect": index > 0])
            }
            let trend: [String: Any] = ["status": "ready", "metric": "quota", "unit": "percentage-points",
                "from": formatter.string(from: now.addingTimeInterval(-3_600)), "to": stamp,
                "bucketSeconds": 300, "balancePoints": points, "totalUsed": 5,
                "coverageSeconds": 3577, "observedAt": stamp]
            var rows: [[String: Any]] = []
            var configs: [AccountConfig] = []
            var responses: [String: [Data]] = [:]
            for index in 0..<30 {
                let id = "synthetic-\(index)"
                let path = "/account-\(index)"
                configs.append(AccountConfig(provider: .snapshot, name: "Synthetic", method: .snapshotURL,
                    location: "https://synthetic.invalid" + path, sourceAccountID: id, serviceLabel: services[index % 3]))
                let row: [String: Any] = ["id": id, "product": products[index % 3], "status": "connected",
                    "lastSuccessAt": stamp, "checkedAt": stamp, "category": "coding",
                    "windows": [["id": "weekly", "label": "每周", "remainingPercent": 75,
                        "startsAt": now.addingTimeInterval(-86_400).timeIntervalSince1970,
                        "resetsAt": now.addingTimeInterval(518_400).timeIntervalSince1970, "usageTrend": trend]]]
                var alternate = row; alternate["credits"] = ["remaining": 42]
                rows.append(row)
                responses[path] = try [row, alternate].map {
                    try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": stamp, "accounts": [$0]], options: [.sortedKeys])
                }
            }
            accounts = configs
            document = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "collectedAt": stamp, "accounts": rows], options: [.sortedKeys])
            let catalog = try SnapshotCatalog.parse(document, source: "synthetic-perf", at: now)
            readings = Dictionary(uniqueKeysWithValues: zip(accounts, catalog.entries).map { ($0.0.id, $0.1.reading) })
            probe = Probe(responses: responses)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            try JSONEncoder().encode(accounts).write(to: state.appendingPathComponent("accounts.json"))
        }

        func store() -> AppStore {
            let probe = self.probe
            let client = ProviderClient(now: { self.now }, credentialReader: { _, _ in throw ProviderError.needsAuth },
                httpReader: { request in try await probe.read(request) },
                sshReader: { _ in throw ProviderError.unavailable })
            return AppStore(directory: state, client: client, startTimers: false, defaults: UserDefaults(suiteName: suite)!)
        }

        func remove() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private actor Probe {
        let responses: [String: [Data]]
        var count = 0
        var alternate = false
        init(responses: [String: [Data]]) { self.responses = responses }
        func toggle() { alternate.toggle() }
        func read(_ request: URLRequest) throws -> Data {
            count += 1
            guard let data = responses[request.url?.path ?? ""] else { throw ProviderError.invalidConfiguration }
            return data[alternate ? 1 : 0]
        }
    }
}
