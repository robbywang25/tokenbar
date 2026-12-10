import Foundation
import XCTest
@testable import TokenBar

final class OfficialUsagePageTests: XCTestCase {
    func testEveryDashboardProductUsesItsOfficialUsageURL() throws {
        let expected: [(String, String)] = [
            ("codex", "https://chatgpt.com/codex/settings/usage"),
            ("chatgpt-dots", "https://chatgpt.com"),
            ("chatgpt-chat", "https://chatgpt.com"),
            ("claude", "https://claude.ai/settings/usage"),
            ("grok", "https://grok.com"),
            ("grok-bot", "https://grok.com"),
            ("cursor", "https://cursor.com/dashboard"),
            ("gemini-cli", "https://geminicli.com/docs/quota-and-pricing/"),
            ("gemini-web", "https://gemini.google.com/usage"),
            ("gemini-api", "https://aistudio.google.com/usage"),
            ("antigravity", "https://antigravity.google/docs/cli/commands/usage/"),
            ("today-cn", "https://todayai.cn/"),
            ("today-global", "https://today.ai/")
        ]
        for (product, url) in expected {
            let page = try XCTUnwrap(OfficialUsagePage.destination(for: snapshot(), reading: reading(product)), product)
            XCTAssertEqual(page.url.absoluteString, url, product)
            XCTAssertEqual(page.url.scheme, "https")
            XCTAssertNil(page.url.user)
            XCTAssertNil(page.url.query)
            XCTAssertTrue(page.accessibilityLabel.contains(page.title))
            XCTAssertTrue(page.accessibilityLabel.contains("官方用量页"))
            XCTAssertEqual(OfficialUsagePage.destination(for: snapshot(source: "god:" + product + "-2"), reading: nil)?.url, page.url)
        }
    }

    func testNativeProvidersHaveLinksBeforeTheirFirstReading() {
        for provider in [ProviderKind.codex, .claude, .grok] {
            let account = AccountConfig(provider: provider, name: "Synthetic", method: .localFile, location: "")
            XCTAssertNotNil(OfficialUsagePage.destination(for: account, reading: nil), provider.rawValue)
        }
    }

    func testLongNumericSourceSuffixesUseTheExactProductDestination() throws {
        for product in ["codex", "chatgpt-dots", "chatgpt-chat", "claude", "grok", "grok-bot", "cursor",
                        "gemini-cli", "gemini-web", "gemini-api", "antigravity", "today-cn", "today-global"] {
            let expected = try XCTUnwrap(OfficialUsagePage.destination(for: snapshot(), reading: reading(product)))
            for suffix in ["1000", "123456789012345678901234567890"] {
                for prefix in ["", "god:"] {
                    let source = prefix + product + "-" + suffix
                    XCTAssertEqual(OfficialUsagePage.destination(for: snapshot(source: source), reading: nil)?.url,
                        expected.url, source)
                }
            }
        }
    }

    func testSourceSuffixesRejectNonnumericAndSimilarProductPrefixes() {
        for source in ["codex-1000x", "codex-x1000", "codex-1.000", "codex-1000-2", "codex-", "codex--1000",
                       "codexlike-1000", "other-codex-1000", "gemini-webextra-1000", "grok-botextra-1000"] {
            for prefix in ["", "god:"] {
                XCTAssertNil(OfficialUsagePage.destination(for: snapshot(source: prefix + source), reading: nil), prefix + source)
            }
        }
    }

    func testKnownServiceAliasesAndNumberedLabelsHaveLinks() {
        for service in ["OpenAI Codex 2", "ChatGPT", "Claude Code", "Anthropic", "Grok Build", "Grok Bot", "xAI", "Cursor", "Google", "Gemini Web 3", "Gemini CLI", "Gemini API 2", "Antigravity", "TodayAI 中国版", "TodayAI 全球版"] {
            XCTAssertNotNil(OfficialUsagePage.destination(for: snapshot(service: service), reading: nil), service)
        }
    }

    func testProductDisambiguatesChatGPTAndGeminiVariants() {
        XCTAssertEqual(OfficialUsagePage.destination(for: snapshot(service: "ChatGPT"), reading: reading("codex"))?.url.absoluteString,
            "https://chatgpt.com/codex/settings/usage")
        XCTAssertEqual(OfficialUsagePage.destination(for: snapshot(service: "Google"), reading: reading("gemini-api"))?.url.absoluteString,
            "https://aistudio.google.com/usage")
        for service in ["Antigravity CLI", "AG CLI 2"] {
            XCTAssertEqual(OfficialUsagePage.destination(for: snapshot(service: service), reading: reading("gemini-cli"))?.url.absoluteString,
                "https://antigravity.google/docs/cli/commands/usage/")
        }
    }

    func testUnknownOrAmbiguousProviderDoesNotInventALink() {
        for account in [snapshot(), snapshot(service: "New Provider"), snapshot(service: "TodayAI"),
                        snapshot(source: "codex-unrecognized"), snapshot(service: "Cursor malicious") ] {
            XCTAssertNil(OfficialUsagePage.destination(for: account, reading: reading("unknown-provider")))
        }
    }

    func testUnknownSnapshotProductDoesNotFallBackToProviderLabel() throws {
        for (provider, product) in [("Google", "vertex-ai"), ("OpenAI", "openai-api")] {
            let document: [String: Any] = ["accounts": [[
                "id": "synthetic", "status": "unsupported", "provider": provider, "product": product
            ]]]
            let catalog = try SnapshotCatalog.parse(object: document, source: "synthetic", at: Date())
            let entry = try XCTUnwrap(catalog.entries.first)
            XCTAssertEqual(entry.serviceLabel, provider)
            XCTAssertEqual(entry.reading.product, product)
            XCTAssertNil(OfficialUsagePage.destination(
                for: snapshot(service: entry.serviceLabel, source: entry.id), reading: entry.reading), product)
        }
    }

    func testUnknownProductDoesNotFallBackToSourceIDOrNativeProvider() {
        let native = AccountConfig(provider: .codex, name: "Synthetic", method: .localFile,
            location: "", serviceLabel: "Custom")
        for account in [snapshot(source: "god:codex-2"), native] {
            XCTAssertNil(OfficialUsagePage.destination(for: account, reading: reading("openai-api")))
        }
    }

    func testEmptyProductKeepsLegacyFallbacks() {
        let native = AccountConfig(provider: .codex, name: "Synthetic", method: .localFile,
            location: "", serviceLabel: "Custom")
        for account in [snapshot(source: "god:codex-2"), snapshot(service: "OpenAI"), native] {
            XCTAssertEqual(OfficialUsagePage.destination(for: account, reading: reading(""))?.url.absoluteString,
                "https://chatgpt.com/codex/settings/usage")
        }
    }

    func testAntigravityCLIAliasesKeepOverrideForUnknownProduct() {
        for service in ["Antigravity CLI", "AG CLI 2"] {
            XCTAssertEqual(OfficialUsagePage.destination(for: snapshot(service: service), reading: reading("unknown-product"))?.url.absoluteString,
                "https://antigravity.google/docs/cli/commands/usage/")
        }
    }

    private func snapshot(service: String? = nil, source: String = "synthetic") -> AccountConfig {
        AccountConfig(provider: .snapshot, name: "Synthetic account", method: .snapshotFile, location: "",
            sourceAccountID: source, serviceLabel: service)
    }

    private func reading(_ product: String) -> AccountReading {
        AccountReading(status: .connected, checkedAt: Date(timeIntervalSince1970: 1_793_155_200), lastSuccessAt: nil, product: product)
    }
}
