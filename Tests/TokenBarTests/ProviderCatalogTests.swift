import Foundation
import XCTest
@testable import TokenBarWidgetShared

final class ProviderCatalogTests: XCTestCase {
    func testPackageResourceIncludesPresentationDefaults() {
        let catalog = ProviderCatalog.shared
        XCTAssertEqual(catalog.providerWeights["google"], 600)
        XCTAssertEqual(catalog.accountWeights["gemini-web-3"], 150)
        XCTAssertEqual(catalog.displayPrefix(kind: "snapshot", serviceLabel: "Gemini.Web 2"), "Gemini Web 2")
        XCTAssertEqual(catalog.displayPrefix(kind: "claude", serviceLabel: nil), "Claude")
        XCTAssertEqual(catalog.urgencyWindowIDs(provider: "Cursor"), ["api"])
        XCTAssertNil(catalog.urgencyWindowIDs(provider: "Codex"))
        XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: "Antigravity"), "antigravity")
        XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: "Antigravity 2"), "antigravity")
        XCTAssertNil(catalog.logo(kind: "snapshot", serviceLabel: "Antigravity CLI"))
        XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: "Gemini CLI"), "googlegemini")
    }

    func testAliasesKeepNumberAndPrecedenceRules() {
        let catalog = ProviderCatalog.shared
        XCTAssertEqual(catalog.providerKey(product: "antigravity", provider: "AG CLI 2"), "google")
        XCTAssertEqual(catalog.providerKey(product: "gemini-cli", provider: "Antigravity"), "antigravity")
        XCTAssertEqual(catalog.providerKey(sourceID: "god:codex-2"), "openai")
        XCTAssertEqual(catalog.providerKey(sourceID: "GROK-2"), "other")
        XCTAssertEqual(catalog.providerKey(sourceID: "ANTIGRAVITY-2"), "antigravity")
        XCTAssertEqual(catalog.displayPrefix(kind: "snapshot", serviceLabel: "TodayCN 2"), "TodayAI 中国版")
        XCTAssertEqual(catalog.displayPrefix(kind: "snapshot", serviceLabel: "Bad\nLabel"), "JSON")
    }

    func testCodingDefaultsKeepProductSourceAndNumberedServiceSemantics() {
        let catalog = ProviderCatalog.shared
        for product in ["chatgpt-dots", "chatgpt-chat", "today-cn", "today-global", "gemini-web", "gemini-api"] {
            XCTAssertFalse(catalog.isCoding(product: product.uppercased(), sourceID: "synthetic", serviceLabel: "Custom"))
            XCTAssertFalse(catalog.isCoding(product: nil, sourceID: "god:" + product.uppercased(), serviceLabel: "Custom"))
        }
        for source in ["gemini-web-2", "gemini-api-2", "today-synthetic"] {
            XCTAssertFalse(catalog.isCoding(product: nil, sourceID: source, serviceLabel: "Custom"))
        }
        for service in ["Gemini API 2", "Gemini Web", "TodayAI 中国版", "ChatGPT Dots", "ChatGPT 聊天 3"] {
            XCTAssertFalse(catalog.isCoding(product: nil, sourceID: "synthetic", serviceLabel: service))
        }
        for (product, source, service): (String?, String, String) in [
            ("codex", "codex-1", "Codex"), ("gemini-cli", "gemini-cli-2", "Gemini CLI 2"),
            ("antigravity", "antigravity-2", "Antigravity 2"), (nil, "synthetic", "Custom"),
            (nil, "synthetic", "GeminiAPI"), ("gemini-web-2", "synthetic", "Custom")
        ] {
            XCTAssertTrue(catalog.isCoding(product: product, sourceID: source, serviceLabel: service))
        }
    }

    func testReportedResetProductsRemainCaseSensitiveAndNumberFallbackIsScoped() {
        let catalog = ProviderCatalog.shared
        for product in ["codex", "claude", "today-cn", "today-global"] {
            XCTAssertTrue(catalog.supportsReportedResetCards(product: product))
            XCTAssertFalse(catalog.supportsReportedResetCards(product: product.uppercased()))
        }
        XCTAssertFalse(catalog.supportsReportedResetCards(product: "grok"))
        XCTAssertFalse(catalog.supportsReportedResetCards(product: "synthetic"))
        XCTAssertEqual(catalog.defaultAccountNumber(sourceID: "antigravity-2", serviceLabel: "Antigravity"), 2)
        XCTAssertEqual(catalog.defaultAccountNumber(sourceID: "ANTIGRAVITY-2", serviceLabel: "aNtIgRaViTy"), 2)
        XCTAssertNil(catalog.defaultAccountNumber(sourceID: "antigravity-2", serviceLabel: "Antigravity 2"))
        XCTAssertNil(catalog.defaultAccountNumber(sourceID: "antigravity-2", serviceLabel: " Antigravity "))
        XCTAssertNil(catalog.defaultAccountNumber(sourceID: "antigravity-3", serviceLabel: "Antigravity"))
        XCTAssertNil(catalog.defaultAccountNumber(sourceID: "god:antigravity-2", serviceLabel: "Antigravity"))
    }

    func testStandaloneAppAndWidgetResourceLookup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for extensionName in ["app", "appex"] {
            let bundleURL = directory.appendingPathComponent("CatalogTest.\(extensionName)")
            let resources = bundleURL.appendingPathComponent("Contents/Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let info: [String: String] = ["CFBundleIdentifier": "test.catalog.\(extensionName)", "CFBundlePackageType": extensionName == "app" ? "APPL" : "XPC!", "CFBundleExecutable": "CatalogTest"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Shared/providers.json")
            try FileManager.default.copyItem(at: source, to: resources.appendingPathComponent("providers.json"))
            let bundle = try XCTUnwrap(Bundle(url: bundleURL))
            let loaded = try ProviderCatalog.load(bundle: bundle, executableURL: nil)
            XCTAssertEqual(loaded.providerWeights, ProviderCatalog.shared.providerWeights)
        }
    }

    func testFallbackStopsAfter256DirectEntriesIncludingNonmatchingEntries() {
        var visits = 0
        let entries = AnyIterator<URL> {
            visits += 1
            guard visits <= 300 else { return nil }
            let name = visits == 256 || visits == 257 ? "Synthetic\(visits)_TokenBarWidgetShared.bundle" : "unrelated-\(visits)"
            return URL(fileURLWithPath: "/tmp").appendingPathComponent(name)
        }
        let candidates = ProviderCatalog.fallbackResourceURLs(entries: entries)
        XCTAssertEqual(visits, 256)
        XCTAssertEqual(candidates, [URL(fileURLWithPath: "/tmp/Synthetic256_TokenBarWidgetShared.bundle/providers.json")])
    }

    func testFallbackFindsResourceBundleWithoutDescendingIntoOtherDirectories() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let resourceBundle = directory.appendingPathComponent("Renamed_TokenBarWidgetShared.bundle")
        let nestedBundle = directory.appendingPathComponent("unrelated/Nested_TokenBarWidgetShared.bundle")
        for bundle in [resourceBundle, nestedBundle] {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Shared/providers.json")
        let resource = resourceBundle.appendingPathComponent("providers.json")
        try FileManager.default.copyItem(at: source, to: resource)
        let candidates = ProviderCatalog.fallbackResourceURLs(in: directory)
        XCTAssertTrue(candidates.contains(resource))
        XCTAssertFalse(candidates.contains { $0.path.contains("Nested_") })
        let loaded = try ProviderCatalog.decode(Data(contentsOf: XCTUnwrap(candidates.first { $0 == resource })))
        XCTAssertEqual(loaded.providerWeights, ProviderCatalog.shared.providerWeights)
    }

    func testRejectsOversizeAndUnsupportedCatalog() throws {
        XCTAssertThrowsError(try ProviderCatalog.decode(Data(repeating: 32, count: 256 * 1_024 + 1)))
        XCTAssertThrowsError(try ProviderCatalog.decode(Data("{}".utf8)))
    }
}
