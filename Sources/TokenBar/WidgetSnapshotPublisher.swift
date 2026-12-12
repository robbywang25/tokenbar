import AppKit
import Foundation
import WidgetKit
import TokenBarWidgetShared

/// Serial disk writes keep shared state in submission order without blocking
/// SwiftUI. Identical visual snapshots with ample freshness lease skip disk I/O
/// and WidgetCenter wakeups so TokenBarWidget stays idle when nothing changed.
@MainActor
final class WidgetSnapshotPublisher {
    struct AccountDigest {
        let presentation: Presentation
        let freshUntil: Date?

        func canReuse(_ previous: Self) -> Bool {
            guard presentation == previous.presentation else { return false }
            // A reset outside the displayed metrics can shorten a single
            // account's lease without changing the earliest deadline overall.
            if let freshUntil, let previousDeadline = previous.freshUntil {
                return freshUntil >= previousDeadline
            }
            return freshUntil == previous.freshUntil
        }
    }

    struct Presentation: Equatable {
        let id: UUID
        let email: String?
        let provider: String
        let plan: String?
        let status: TokenBarWidgetStatus
        let historicalObservation: Date?
        let historicalRankingExpiry: Date?
        let metrics: [TokenBarWidgetMetric]
        let resetCards: Int?
        let resetCardExpirations: [Date]?
        let urgencyWindow: QuotaUrgencyWindow?
        let displayOrder: AccountDisplayOrder?
        let widgetPriority: TokenWidgetPriority?
        let unsubscribed: Bool?
    }

    private let queue = DispatchQueue(label: "wang.robby.tokenbar.widget-snapshot", qos: .utility)
    private var sequence = 0
    private var lastWrittenSequence = 0
    private var pendingWrites = 0
    private var lastReload: Date = .distantPast
    private var pendingReload: DispatchWorkItem?
    private var pendingReloadStarted: TimeInterval?
    private var previousAccountIDs: [UUID]?
    private var lastPublishedDigests: [AccountDigest]?
    private var lastEarliestFreshUntil: Date?
    private var pausedForSleep = false
    private var sleepObservers: [NSObjectProtocol] = []
    nonisolated static let minimumReloadInterval: TimeInterval = 30
    nonisolated static func leaseRenewalLeadTime(pollInterval: TimeInterval) -> TimeInterval {
        pollInterval + minimumReloadInterval + 5
    }
    private let currentMaxPollInterval: (TokenBarWidgetSnapshot) -> TimeInterval
    private let now: () -> Date
    private let writeSnapshot: (TokenBarWidgetSnapshot) throws -> Void
    private let reload: () -> Void
    private let notificationCenter: NotificationCenter
    private let publishingEnabled: Bool
    private var latestSnapshot: TokenBarWidgetSnapshot?
    private var lastPublishedAccountCount: Int?
    private var forceReload = false

    init(write: ((TokenBarWidgetSnapshot) throws -> Void)? = nil,
         reload: @escaping () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: TokenBarWidgetConstants.kind) },
         notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         currentMaxPollInterval: @escaping (TokenBarWidgetSnapshot) -> TimeInterval = { _ in 60 },
         now: @escaping () -> Date = Date.init) {
        self.writeSnapshot = write ?? { snapshot in
            try TokenBarWidgetSnapshotStore.write(snapshot, directory: TokenBarWidgetSnapshotStore.containerDirectory())
        }
        self.reload = reload
        self.notificationCenter = notificationCenter
        self.currentMaxPollInterval = currentMaxPollInterval
        self.now = now
        publishingEnabled = write != nil || Bundle.main.object(forInfoDictionaryKey: "TokenBarAppGroup") is String
        let center = notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pausedForSleep = true
                    self?.pendingReload?.cancel()
                    self?.pendingReload = nil
                    self?.pendingReloadStarted = nil
                }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pausedForSleep = false
                    self.lastPublishedDigests = nil
                    self.forceReload = true
                    if let snapshot = self.latestSnapshot { self.submit(snapshot) }
                }
            })
        }
    }

    deinit {
        for observer in sleepObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    nonisolated static func shouldPublish(_ snapshot: TokenBarWidgetSnapshot,
                              previousDigests: [AccountDigest]?,
                              previousEarliestFreshUntil: Date?,
                              at now: Date = Date(),
                              leadTime: TimeInterval = leaseRenewalLeadTime(pollInterval: 60)) -> (publish: Bool, visualChange: Bool, digests: [AccountDigest], earliestFreshUntil: Date?) {
        let digests = snapshot.accounts.map { account in
            let status = account.displayStatus(at: now)
            let live = status == .connected
            let presentation = Presentation(
                id: account.id,
                email: account.email,
                provider: account.provider,
                plan: account.plan,
                status: status,
                historicalObservation: live ? nil : account.valueObservedAt ?? account.observedAt,
                historicalRankingExpiry: live ? nil : account.rankingExpiresAt,
                metrics: account.metrics,
                resetCards: account.resetCards,
                resetCardExpirations: account.resetCardExpirations,
                urgencyWindow: account.urgencyWindow,
                displayOrder: account.displayOrder,
                widgetPriority: account.widgetPriority,
                unsubscribed: account.unsubscribed
            )
            return AccountDigest(presentation: presentation, freshUntil: live ? account.freshUntil : nil)
        }
        let earliestFreshUntil = digests.compactMap(\.freshUntil).min()

        guard let previousDigests else {
            return (true, true, digests, earliestFreshUntil)
        }
        if digests.count != previousDigests.count || !zip(digests, previousDigests).allSatisfy({ $0.canReuse($1) }) {
            return (true, true, digests, earliestFreshUntil)
        }
        // Visually identical: only extend the disk snapshot if at least one live
        // account's previous freshUntil lease is approaching expiration.
        if earliestFreshUntil != nil {
            if let prevUntil = previousEarliestFreshUntil, prevUntil.timeIntervalSince(now) > leadTime {
                return (false, false, digests, prevUntil)
            }
            return (true, false, digests, earliestFreshUntil)
        }
        return (false, false, digests, nil)
    }

    func submit(_ snapshot: TokenBarWidgetSnapshot) {
        latestSnapshot = snapshot
        guard !pausedForSleep, publishingEnabled else { return }
        let now = now()
        let decision = Self.shouldPublish(
            snapshot,
            previousDigests: lastPublishedDigests,
            previousEarliestFreshUntil: lastEarliestFreshUntil,
            at: now,
            leadTime: Self.leaseRenewalLeadTime(pollInterval: currentMaxPollInterval(snapshot))
        )
        guard decision.publish || pendingWrites > 0 || snapshot.accountCount != lastPublishedAccountCount else { return }

        sequence += 1
        pendingWrites += 1
        let submittedSequence = sequence
        let ids = snapshot.accounts.map(\.id)
        let visualChange = decision.visualChange || snapshot.accountCount != lastPublishedAccountCount
        let forceReload = self.forceReload
        let write = writeSnapshot
        queue.async { [weak self] in
            let succeeded: Bool
            do { try write(snapshot); succeeded = true }
            catch {
                Diagnostics.shared.recordWidgetWriteFailure()
                succeeded = false
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingWrites -= 1
                guard succeeded, submittedSequence > self.lastWrittenSequence else { return }
                self.lastWrittenSequence = submittedSequence
                self.lastPublishedDigests = decision.digests
                self.lastEarliestFreshUntil = decision.earliestFreshUntil
                self.lastPublishedAccountCount = snapshot.accountCount
                let structuralChange = self.previousAccountIDs != ids
                self.previousAccountIDs = ids
                guard !self.pausedForSleep else { return }
                self.forceReload = false
                let nextReload = self.lastReload.addingTimeInterval(Self.minimumReloadInterval)
                let expiresBeforeReload = decision.earliestFreshUntil.map { $0 <= nextReload } ?? false
                let urgentUpdate = visualChange && (expiresBeforeReload || self.now().timeIntervalSince(self.lastReload) >= 15)
                self.requestReload(immediately: forceReload || structuralChange || urgentUpdate)
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { Task { @MainActor in continuation.resume() } }
        }
    }

    private func requestReload(immediately: Bool) {
        let delay = Self.minimumReloadInterval - now().timeIntervalSince(lastReload)
        if immediately || delay <= 0 {
            pendingReload?.cancel()
            pendingReload = nil
            lastReload = now()
            Diagnostics.shared.recordWidgetReload(delay: pendingReloadStarted.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0)
            pendingReloadStarted = nil
            reload()
        } else {
            Diagnostics.shared.recordWidgetDeferral()
            guard pendingReload == nil else { return }
            pendingReloadStarted = ProcessInfo.processInfo.systemUptime
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.pausedForSleep else { return }
                self.pendingReload = nil
                self.requestReload(immediately: true)
            }
            pendingReload = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}
