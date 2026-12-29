import Foundation

/// Presentation only. Never put a label's rounded value back into the reading,
/// history, ranking or threshold calculations.
public enum QuotaDisplay {
    public static func percent(_ value: Double?, compact: Bool = false) -> String? {
        guard let value, value.isFinite, (0...100).contains(value) else { return nil }
        if value == 0 { return "0%" }
        if compact { return value < 1 ? "<1%" : "\(Int(value))%" }
        if value < 0.1 { return "<0.1%" }
        // No integer boundary can be crossed, even one configured by the user.
        // Keep ASCII decimal points in the portable widget snapshot.
        let whole = Int(value)
        let tenths = min(9, max(0, Int(value * 10) - whole * 10))
        return tenths == 0 ? "\(whole)%" : "\(whole).\(tenths)%"
    }

    public static func amount(_ value: Double?, locale: Locale = .autoupdatingCurrent) -> String? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        if value == 0 { return "0" }
        if value < 0.01 { return "<0.01" }
        return value.formatted(.number.locale(locale).precision(.fractionLength(0...2)))
    }
}
