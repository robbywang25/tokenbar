import AppKit
import Foundation
import WidgetKit
import TokenBarWidgetShared

/// Serial disk writes keep shared state in submission order without blocking
/// SwiftUI. Identical visual snapshots with ample freshness lease skip disk I/O
/// and WidgetCenter wakeups so TokenBarWidget stays idle when nothing changed.
@MainActor
final class WidgetSnapshotPublisher {
    struct AccountDigest: Equatable {
        let id: UUID
        let email: String?
        let provider: String
        let plan: String?
        let status: TokenBarWidgetStatus
        let isFresh: Bool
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
    private var lastReload: Date = .distantPast
    private var pendingReload: DispatchWorkItem?
    private var previousAccountIDs: [UUID]?
    private var lastPublishedDigests: [AccountDigest]?
    private var lastEarliestFreshUntil: Date?
    private var pausedForSleep = false
    private var sleepObservers: [NSObjectProtocol] = []
    private let minimumReloadInterval: TimeInterval = 75
    private let leaseRenewalLeadTime: TimeInterval = 45

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pausedForSleep = true
                    self?.pendingReload?.cancel()
                    self?.pendingReload = nil
                }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            sleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pausedForSleep = false
                }
            })
        }
    }

    deinit {
        for observer in sleepObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    nonisolated static func shouldPublish(_ snapshot: TokenBarWidgetSnapshot,
                              previousDigests: [AccountDigest]?,
                              previousEarliestFreshUntil: Date?,
                              at now: Date = Date(),
                              leadTime: TimeInterval = 45) -> (publish: Bool, visualChange: Bool, digests: [AccountDigest], earliestFreshUntil: Date?) {
        let digests = snapshot.accounts.map { account in
            AccountDigest(
                id: account.id,
                email: account.email,
                provider: account.provider,
                plan: account.plan,
                status: account.displayStatus(at: snapshot.generatedAt),
                isFresh: account.freshnessLevel(at: snapshot.generatedAt) == .fresh,
                metrics: account.metrics,
                resetCards: account.resetCards,
                resetCardExpirations: account.resetCardExpirations,
                urgencyWindow: account.urgencyWindow,
                displayOrder: account.displayOrder,
                widgetPriority: account.widgetPriority,
                unsubscribed: account.unsubscribed
            )
        }
        let earliestFreshUntil = snapshot.accounts
            .filter { $0.freshnessLevel(at: snapshot.generatedAt) == .fresh }
            .compactMap(\.freshUntil)
            .min()

        guard let previousDigests else {
            return (true, true, digests, earliestFreshUntil)
        }
        if digests != previousDigests {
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
        guard !pausedForSleep else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "TokenBarAppGroup") is String else { return }
        let now = Date()
        let decision = Self.shouldPublish(
            snapshot,
            previousDigests: lastPublishedDigests,
            previousEarliestFreshUntil: lastEarliestFreshUntil,
            at: now,
            leadTime: leaseRenewalLeadTime
        )
        guard decision.publish else { return }
        lastPublishedDigests = decision.digests
        lastEarliestFreshUntil = decision.earliestFreshUntil

        sequence += 1
        let submittedSequence = sequence
        let ids = snapshot.accounts.map(\.id)
        let visualChange = decision.visualChange
        queue.async { [weak self] in
            do {
                let directory = try TokenBarWidgetSnapshotStore.containerDirectory()
                try TokenBarWidgetSnapshotStore.write(snapshot, directory: directory)
                Task { @MainActor [weak self] in
                    guard let self, self.sequence == submittedSequence, !self.pausedForSleep else { return }
                    let structuralChange = self.previousAccountIDs != ids
                    self.previousAccountIDs = ids
                    self.requestReload(immediately: structuralChange || (visualChange && Date().timeIntervalSince(self.lastReload) >= 15))
                }
            } catch {
                // No fallback to account files or network access. A previously
                // rendered widget will become stale using its existing timeline.
            }
        }
    }

    private func requestReload(immediately: Bool) {
        let delay = minimumReloadInterval - Date().timeIntervalSince(lastReload)
        if immediately || delay <= 0 {
            pendingReload?.cancel()
            pendingReload = nil
            lastReload = Date()
            WidgetCenter.shared.reloadTimelines(ofKind: TokenBarWidgetConstants.kind)
        } else if pendingReload == nil {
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
