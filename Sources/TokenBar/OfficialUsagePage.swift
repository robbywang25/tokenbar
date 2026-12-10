import Foundation
import TokenBarWidgetShared

/// Keep destinations aligned with the dashboard's usageUrl catalog in
/// site-admin/services/tokens/{model,gemini-source,today-source}.mjs.
/// These are fixed public destinations; source-provided URLs are never opened.
struct OfficialUsagePage {
    let title: String
    let url: URL
    private let products: [String]
    private let aliases: [String]

    var accessibilityLabel: String { "打开 \(title) 官方用量页" }

    private init(_ title: String, _ url: String, products: [String], aliases: [String]) {
        self.title = title
        self.url = URL(string: url)!
        self.products = products
        self.aliases = aliases
    }

    private static let pages: [Self] = [
        .init("Codex", "https://chatgpt.com/codex/settings/usage", products: ["codex"], aliases: ["codex", "openaicodex", "openai"]),
        .init("ChatGPT", "https://chatgpt.com", products: ["chatgpt-dots", "chatgpt-chat"], aliases: ["chatgpt", "chatgptdots", "chatgpt聊天"]),
        .init("Claude", "https://claude.ai/settings/usage", products: ["claude"], aliases: ["claude", "claudecode", "anthropic"]),
        .init("Grok", "https://grok.com", products: ["grok", "grok-bot"], aliases: ["grok", "grokbuild", "grokbot", "xai"]),
        .init("Cursor", "https://cursor.com/dashboard", products: ["cursor"], aliases: ["cursor"]),
        .init("Gemini CLI", "https://geminicli.com/docs/quota-and-pricing/", products: ["gemini-cli"], aliases: ["geminicli"]),
        .init("Gemini", "https://gemini.google.com/usage", products: ["gemini-web"], aliases: ["gemini", "geminiweb", "google"]),
        .init("Gemini API", "https://aistudio.google.com/usage", products: ["gemini-api"], aliases: ["geminiapi"]),
        .init("Antigravity", "https://antigravity.google/docs/cli/commands/usage/", products: ["antigravity"], aliases: ["antigravity", "antigravitycli", "agcli"]),
        .init("TodayAI 中国版", "https://todayai.cn/", products: ["today-cn"], aliases: ["todaycn", "todayai中国版"]),
        .init("TodayAI 全球版", "https://today.ai/", products: ["today-global"], aliases: ["todayglobal", "todayai全球版"])
    ]

    static func destination(for account: AccountConfig, reading: AccountReading?) -> Self? {
        let service = normalizedService(account.displayService)
        // The dashboard presents Antigravity CLI under the gemini-cli product.
        if ["antigravitycli", "agcli"].contains(service) {
            return pages.first { $0.products.contains("antigravity") }
        }
        if let product = reading?.product?.lowercased(), !product.isEmpty {
            return pages.first { $0.products.contains(product) }
        }
        let sourceID = account.orderingSourceID.lowercased()
        if let page = pages.first(where: { page in
            page.products.contains { sourceID == $0 || sourceID.range(of: "^" + NSRegularExpression.escapedPattern(for: $0) + "-[0-9]{1,3}$", options: .regularExpression) != nil }
        }) { return page }
        if let page = pages.first(where: { $0.aliases.contains(service) }) { return page }
        guard account.provider != .snapshot else { return nil }
        return pages.first { $0.products.contains(account.provider.rawValue) }
    }

    private static func normalizedService(_ service: String) -> String {
        ProviderCatalog.splitNumberedLabel(service.lowercased()).base.filter { !" ._-".contains($0) }
    }
}
