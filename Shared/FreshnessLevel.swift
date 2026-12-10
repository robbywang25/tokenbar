import Foundation

public enum ObservationClock {
    public static let futureTolerance: TimeInterval = 60
}

/// Display freshness is independent of transport health and ranking grace.
public enum FreshnessLevel: String, Codable, Equatable, Sendable {
    case fresh, stale

    public static let maximumAge: TimeInterval = 120
    public static let futureTolerance = ObservationClock.futureTolerance

    public static func deadline(observedAt: Date?, sourceObservedAt: Date? = nil,
                                sourceTimeRequired: Bool = false, additionalObservations: [Date] = [],
                                resetsAt: [Date] = []) -> Date? {
        guard let observedAt, valid(observedAt),
              !sourceTimeRequired || sourceObservedAt != nil else { return nil }
        let observations = [observedAt] + (sourceObservedAt.map { [$0] } ?? []) + additionalObservations
        guard observations.allSatisfy(valid), resetsAt.allSatisfy(valid) else { return nil }
        return (observations.map { $0.addingTimeInterval(maximumAge) } + resetsAt).min()
    }

    public static func classify(isConnected: Bool, observedAt: Date?, at now: Date,
                                sourceObservedAt: Date? = nil, sourceTimeRequired: Bool = false,
                                additionalObservations: [Date] = [], resetsAt: [Date] = [],
                                validUntil: Date? = nil, requiresValidUntil: Bool = false,
                                historical: Bool = false) -> Self {
        guard isConnected, !historical, valid(now),
              !requiresValidUntil || validUntil != nil,
              let deadline = deadline(observedAt: observedAt, sourceObservedAt: sourceObservedAt,
                  sourceTimeRequired: sourceTimeRequired, additionalObservations: additionalObservations, resetsAt: resetsAt),
              now < deadline else { return .stale }
        let observations = [observedAt, sourceObservedAt].compactMap { $0 } + additionalObservations
        guard observations.allSatisfy({ $0 <= now.addingTimeInterval(futureTolerance) }),
              validUntil.map({ valid($0) && $0 <= deadline && now < $0 }) ?? true else { return .stale }
        return .fresh
    }

    public func formattedValue(_ value: String, observedAt: Date?) -> String {
        guard let observedAt, Self.valid(observedAt), value != "—" else { return "—" }
        return self == .stale ? "~" + value : value
    }

    public func observationText(observedAt: Date?, at now: Date, calendar: Calendar = .current) -> String? {
        guard self == .stale, let observedAt, Self.valid(observedAt) else { return nil }
        return "上次 " + Self.observationTime(observedAt, at: now, calendar: calendar)
    }

    public static func observationTime(_ observedAt: Date, at now: Date, calendar: Calendar = .current) -> String {
        // Some Foundation versions return plausible components for instants far outside any calendar's range,
        // so bound the instant itself (same year-10000 ceiling as reset calendar history).
        let seconds = observedAt.timeIntervalSince1970
        guard seconds.isFinite, seconds > 0, seconds < 253_402_300_800 else { return "时间未知" }
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: observedAt)
        guard let month = parts.month, month > 0,
              let day = parts.day, day > 0,
              let hour = parts.hour, (0..<24).contains(hour),
              let minute = parts.minute, (0..<60).contains(minute) else { return "时间未知" }
        if calendar.isDate(observedAt, inSameDayAs: now) {
            return String(format: "%02d:%02d", hour, minute)
        }
        return String(format: "%d/%d %02d:%02d", month, day, hour, minute)
    }

    private static func valid(_ date: Date) -> Bool { date.timeIntervalSince1970.isFinite }
}

