import Foundation

enum SubscriptionPlanLabel {
    /// Current Work/Codex allowance per Pro tier, verified December 2026.
    /// https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers
    /// Older snapshots can carry the previous multiplier. Keep those readings intact.
    static func displayName(planName: String?, multiplier _: Int?, isCodex: Bool) -> String? {
        guard let planName, !planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard isCodex else { return planName }

        switch planName {
        case "ChatGPT Pro 100": return "Pro 10x"
        case "ChatGPT Pro 200": return "Pro 20x"
        case "ChatGPT Pro 500": return "Pro 50x"
        default:
            let prefix = "ChatGPT "
            return planName.hasPrefix(prefix) ? String(planName.dropFirst(prefix.count)) : planName
        }
    }
}
