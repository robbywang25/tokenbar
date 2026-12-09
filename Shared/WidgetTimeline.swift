import Foundation

public enum TokenBarWidgetTimeline {
    public static func dates(snapshot: TokenBarWidgetSnapshot, after now: Date, before nextRead: Date) -> [Date] {
        // Schedule only exact semantic transition instants (freshness expiry,
        // urgency threshold crossings, ranking grace expiry, and card expiry).
        // Nothing in TokenBarWidgetView renders relative elapsed minutes, so
        // synthetic 60-second ticks only waste WidgetKit CPU.
        let liveAccounts = snapshot.accounts.filter { $0.freshnessLevel(at: now) == .fresh }
        let freshness = liveAccounts.compactMap(\.freshUntil).filter { $0 > now && $0 < nextRead }
        let urgency = snapshot.urgencyBoundaryDates(after: now, before: nextRead)
        let ranking = snapshot.accounts.filter { $0.isWithinRankingGrace(at: now) }
            .compactMap(\.rankingExpiresAt).filter { $0 > now }
        let cardExpirations = snapshot.resetCardBoundaryDates(after: now)
        return Set([now] + (freshness + urgency + ranking + cardExpirations).filter { $0 > now && $0 < nextRead }).sorted()
    }
}

