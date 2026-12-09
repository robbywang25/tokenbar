import SwiftUI
import XCTest
@testable import TokenBar

final class ProviderDisplayEquivalenceTests: XCTestCase {
    func testExplicitNumberedServiceOverridesConflictingProductSourceAndNativeProvider() {
        let google = Color(red: 0.259, green: 0.522, blue: 0.957)
        let cases: [([String], String, Color)] = [
            (["Codex", "ChatGPT", "OpenAI"], "terminal", .primary),
            (["Claude Code", "Claude", "Anthropic"], "sparkle", Color(red: 0.73, green: 0.43, blue: 0.30)),
            (["Grok Build"], "bolt", .purple),
            (["Grok Bot", "GrokBot"], "bubble.left.and.bubble.right", .indigo),
            (["Cursor"], "cursorarrow", .primary),
            (["Gemini CLI", "Antigravity CLI", "AG CLI"], "chevron.left.forwardslash.chevron.right", google),
            (["Gemini API"], "cpu", google),
            (["Google", "Gemini", "Gemini Web"], "sparkles", google),
            (["Antigravity"], "diamond", Color(red: 0.486, green: 0.227, blue: 0.929)),
            (["TodayAI", "TodayAI 中国版", "TodayAI 全球版"], "sun.max", Color(red: 0.055, green: 0.647, blue: 0.914))
        ]
        for (aliases, symbol, color) in cases {
            for service in aliases {
                for kind in ProviderKind.allCases {
                    let account = AccountConfig(provider: kind, name: "Synthetic", method: .snapshotFile,
                        location: "/synthetic.json", sourceAccountID: "antigravity-2", serviceLabel: "  " + service + " 12  ")
                    let result = DashboardView.accountPresentation(for: account, product: "gemini-api")
                    XCTAssertEqual(result.symbol, symbol, service)
                    XCTAssertEqual(result.color, color, service)
                }
            }
        }
    }

    func testUnknownServiceKeepsProviderInferenceBeforeNativePresentationFallback() {
        let account = AccountConfig(provider: .grok, name: "Synthetic", method: .snapshotFile,
            location: "/synthetic.json", sourceAccountID: "gemini-cli-2", serviceLabel: "Custom")
        let inferred = DashboardView.accountPresentation(for: account, product: "gemini-cli")
        XCTAssertEqual(inferred.symbol, "sparkles")
        XCTAssertEqual(inferred.color, Color(red: 0.259, green: 0.522, blue: 0.957))
        let unknown = AccountConfig(provider: .snapshot, name: "Synthetic", method: .snapshotFile,
            location: "/synthetic.json", sourceAccountID: "custom", serviceLabel: "Custom")
        let fallback = DashboardView.accountPresentation(for: unknown)
        XCTAssertEqual(fallback.symbol, "externaldrive")
        XCTAssertEqual(fallback.color, .blue)
        XCTAssertEqual(ProviderKind.claude.title, "Claude Code")
        XCTAssertEqual(ProviderKind.grok.title, "Grok Build")
        XCTAssertEqual(DashboardAccountGroup(id: "xai", accounts: []).title, "xAI")
        XCTAssertEqual(DashboardAccountGroup(id: "custom", accounts: []).title, "其他")
    }

    func testSnapshotFallbackLabelsKeepExactPrefixAndFieldPrecedence() throws {
        let cases = [("antigravity-extra", "Antigravity"), ("codex-extra", "Codex"),
                     ("claude-extra", "Claude Code"), ("grok-bot", "Grok Bot"), ("grok-bot-extra", "grok-bot-extra"),
                     ("grok-buildextra", "Grok Build"), ("grok-extra", "grok-extra"), ("cursor-extra", "Cursor"),
                     ("gemini-web-extra", "Gemini Web"), ("gemini-cli-extra", "Gemini CLI"), ("gemini-api-extra", "Gemini API"),
                     ("CODEX", "CODEX"), ("god:codex-extra", "god:codex-extra")]
        for (id, label) in cases {
            let root: [String: Any] = ["accounts": [["id": id, "status": "unsupported"]]]
            let result = try SnapshotCatalog.parse(object: root, source: "synthetic", at: Date())
            XCTAssertEqual(result.entries.first?.serviceLabel, label, id)
        }
        let root: [String: Any] = ["accounts": [["id": "codex-extra", "status": "unsupported",
                                               "serviceLabel": "Custom", "provider": "Claude", "product": "gemini-api"]]]
        XCTAssertEqual(try SnapshotCatalog.parse(object: root, source: "synthetic", at: Date()).entries.first?.serviceLabel, "Custom")
    }
}
