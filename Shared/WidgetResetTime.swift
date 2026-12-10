import Foundation

/// Reset timestamp formatting shared with the standalone widget extension.
public enum WidgetResetTime {
    public static func displayText(components: DateComponents, currentYear: Int?) -> String {
        guard let year = components.year, let month = components.month, let day = components.day,
              let hour = components.hour, let minute = components.minute else { return "—" }
        if year == currentYear {
            return String(format: "%d/%d %02d:%02d", month, day, hour, minute)
        }
        return String(format: "%04d/%d/%d %02d:%02d", year, month, day, hour, minute)
    }

    /// A missing component must be announced as unknown by the caller.
    public static func accessibilityText(components: DateComponents, timeZoneName: String) -> String? {
        guard let year = components.year, let month = components.month, let day = components.day,
              let hour = components.hour, let minute = components.minute else { return nil }
        return String(format: "%04d年%d月%d日 %02d:%02d %@", year, month, day, hour, minute, timeZoneName)
    }
}
