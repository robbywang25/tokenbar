import Foundation
import SwiftUI

private final class ProviderCatalogBundleAnchor: NSObject {}

/// Presentation defaults are shared by the package executable and the separately
/// compiled widget. Both load the same JSON rather than duplicating tables.
public struct ProviderCatalog: Decodable, Sendable {
    public let version: Int
    public let defaultProviderKey: String
    public let defaultAccountWeight: Int
    public let providerWeights: [String: Int]
    public let accountWeights: [String: Int]
    private let nativePrefixes: [String: String]
    private let displayPrefixes: [String: DisplayPrefix]
    private let providerRules: [ProviderRule]
    private let urgencyWindowOverrides: [String: [String]]
    private let chatProductOrSourceIDs: Set<String>
    private let nonCodingProductOrSourceIDs: Set<String>
    private let nonCodingSourcePrefixes: [String]
    private let nonCodingServices: Set<String>
    private let nonCodingServicePrefixes: [String]
    private let reportedResetProducts: Set<String>
    private let defaultAccountNumbers: [String: DefaultAccountNumber]

    private struct DefaultAccountNumber: Decodable, Sendable {
        let serviceLabel: String
        let number: Int
    }

    private struct DisplayPrefix: Decodable, Sendable {
        let text: String
        let preserveNumber: Bool
        let logo: String?
    }

    private struct ProviderRule: Decodable, Sendable {
        let providerKey: String
        var products: [String] = []
        var aliases: [String] = []
        var aliasPrefixes: [String] = []
        var sourceIDs: [String] = []
        var sourcePrefixes: [String] = []
        var caseInsensitiveSource: Bool = false

        enum CodingKeys: String, CodingKey {
            case providerKey, products, aliases, aliasPrefixes, sourceIDs, sourcePrefixes, caseInsensitiveSource
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            providerKey = try values.decode(String.self, forKey: .providerKey)
            products = try values.decodeIfPresent([String].self, forKey: .products) ?? []
            aliases = try values.decodeIfPresent([String].self, forKey: .aliases) ?? []
            aliasPrefixes = try values.decodeIfPresent([String].self, forKey: .aliasPrefixes) ?? []
            sourceIDs = try values.decodeIfPresent([String].self, forKey: .sourceIDs) ?? []
            sourcePrefixes = try values.decodeIfPresent([String].self, forKey: .sourcePrefixes) ?? []
            caseInsensitiveSource = try values.decodeIfPresent(Bool.self, forKey: .caseInsensitiveSource) ?? false
        }
    }

    public static let shared: ProviderCatalog = {
        do { return try load() }
        catch { preconditionFailure("缺少有效的服务目录资源。") }
    }()

    public static func decode(_ data: Data) throws -> ProviderCatalog {
        guard data.count <= 256 * 1_024 else { throw CatalogError.invalidResource }
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        guard catalog.version == 1, catalog.providerWeights[catalog.defaultProviderKey] != nil,
              catalog.providerRules.allSatisfy({ catalog.providerWeights[$0.providerKey] != nil }) else {
            throw CatalogError.invalidResource
        }
        return catalog
    }

    // SwiftPM emits a resource bundle alongside the binary or .xctest bundle.
    // Standalone app and widget builds copy the JSON into their own Resources directory instead.
    public static func load(bundle: Bundle = .main, executableURL: URL? = Bundle.main.executableURL) throws -> ProviderCatalog {
        var candidates = [bundle.url(forResource: "providers", withExtension: "json")]
        let anchor = Bundle(for: ProviderCatalogBundleAnchor.self)
        var directories: [URL?] = [
            bundle.resourceURL,
            bundle.bundleURL,
            bundle.bundleURL.deletingLastPathComponent(),
            executableURL?.deletingLastPathComponent()
        ]
        if bundle === Bundle.main {
            directories.append(contentsOf: [
                anchor.resourceURL,
                anchor.bundleURL,
                anchor.bundleURL.deletingLastPathComponent()
            ])
        }
        #if DEBUG
        if bundle === Bundle.main,
           let path = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"]
            ?? ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_URL"] {
            directories.insert(URL(fileURLWithPath: path), at: 0)
        }
        #endif
        let resourceBundleNames = ["TokenBar_TokenBarWidgetShared.bundle", "tokenbar_TokenBarWidgetShared.bundle"]
        for case let directory? in directories {
            for resourceBundleName in resourceBundleNames {
                let resourceBundle = directory.appendingPathComponent(resourceBundleName)
                candidates.append(Bundle(url: resourceBundle)?.url(forResource: "providers", withExtension: "json"))
                candidates.append(resourceBundle.appendingPathComponent("providers.json"))
            }
        }
        // Try every explicit resource path before scanning any directory.
        if let catalog = try loadFirstResource(candidates) { return catalog }
        if bundle === Bundle.main {
            for case let directory? in directories {
                if let catalog = try loadFirstResource(fallbackResourceURLs(in: directory)) { return catalog }
            }
        }
        throw CatalogError.invalidResource
    }

    private static func loadFirstResource(_ candidates: [URL?]) throws -> ProviderCatalog? {
        for case let url? in candidates {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 256 * 1_024 + 1) ?? Data()
            return try decode(data)
        }
        return nil
    }

    static func fallbackResourceURLs(in directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants, .skipsPackageDescendants]
        ) else { return [] }
        return fallbackResourceURLs(entries: AnyIterator { enumerator.nextObject() as? URL })
    }

    static func fallbackResourceURLs(entries: AnyIterator<URL>) -> [URL] {
        var candidates: [URL] = []
        // Count all direct children, including unrelated entries, and never request a 257th.
        for _ in 0..<256 {
            guard let entry = entries.next() else { break }
            guard entry.lastPathComponent.hasSuffix("_TokenBarWidgetShared.bundle") else { continue }
            candidates.append(contentsOf: [
                Bundle(url: entry)?.url(forResource: "providers", withExtension: "json"),
                entry.appendingPathComponent("providers.json")
            ].compactMap { $0 })
        }
        return candidates
    }

    public func providerKey(product: String? = nil, provider: String? = nil, sourceID: String = "") -> String {
        let product = product?.lowercased() ?? ""
        let rawProvider = provider?.lowercased() ?? ""
        let baseProvider = Self.splitNumberedLabel(rawProvider).base
        let id = AccountDisplayOrder.sourceID(sourceID)
        for rule in providerRules {
            let source = rule.caseInsensitiveSource ? id.lowercased() : id
            if rule.products.contains(product) || rule.aliases.contains(rawProvider) || rule.aliases.contains(baseProvider)
                || rule.aliasPrefixes.contains(where: { rawProvider.hasPrefix($0) || baseProvider.hasPrefix($0) })
                || rule.sourceIDs.contains(source) || rule.sourcePrefixes.contains(where: source.hasPrefix) {
                return rule.providerKey
            }
        }
        return defaultProviderKey
    }

    public func displayPrefix(kind: String, serviceLabel: String?) -> String {
        if let prefix = nativePrefixes[kind] { return prefix }
        let raw = serviceLabel ?? ""
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return "JSON" }
        let label = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
        guard !label.isEmpty,
              label.range(of: "\\A[\\p{L}\\p{N} ._-]+\\z", options: .regularExpression) != nil else { return "JSON" }
        let parts = Self.splitNumberedLabel(label)
        let key = parts.base.lowercased().filter { !" ._-".contains($0) }
        if let prefix = displayPrefixes[key] { return prefix.text + (prefix.preserveNumber ? parts.suffix : "") }
        return label.count > 8 ? String(label.prefix(8)) + "…" : label
    }

    public func logo(kind: String, serviceLabel: String?) -> String? {
        let label = kind == "snapshot" ? serviceLabel ?? "" : nativePrefixes[kind] ?? ""
        guard !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let base = Self.splitNumberedLabel(label).base.lowercased().filter { !" ._-".contains($0) }
        return displayPrefixes[base]?.logo
    }

    public func urgencyWindowIDs(provider: String) -> [String]? {
        urgencyWindowIDs(providerKey: providerKey(provider: provider))
    }

    public func urgencyWindowIDs(providerKey: String) -> [String]? {
        urgencyWindowOverrides.first { self.providerKey(provider: $0.key) == providerKey }?.value
    }

    public func isCoding(product: String?, sourceID: String, serviceLabel: String) -> Bool {
        let product = product?.lowercased() ?? ""
        let source = AccountDisplayOrder.sourceID(sourceID).lowercased()
        let service = Self.splitNumberedLabel(serviceLabel).base.lowercased()
        return !chatProductOrSourceIDs.contains(product) && !chatProductOrSourceIDs.contains(source)
            && !nonCodingProductOrSourceIDs.contains(product) && !nonCodingProductOrSourceIDs.contains(source)
            && !nonCodingSourcePrefixes.contains(where: source.hasPrefix)
            && !nonCodingServices.contains(service) && !nonCodingServicePrefixes.contains(where: service.hasPrefix)
    }

    public func supportsReportedResetCards(product: String) -> Bool { reportedResetProducts.contains(product) }

    public func defaultAccountNumber(sourceID: String, serviceLabel: String) -> Int? {
        guard let value = defaultAccountNumbers[sourceID.lowercased()],
              serviceLabel.caseInsensitiveCompare(value.serviceLabel) == .orderedSame else { return nil }
        return value.number
    }


    public static func splitNumberedLabel(_ label: String) -> (base: String, suffix: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: " [0-9]{1,3}\\z", options: .regularExpression) else { return (trimmed, "") }
        return (String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines), String(trimmed[range]))
    }

    private enum CatalogError: Error { case invalidResource }
}

public enum ProviderDisplayMetadata {
    private static let googleBlue = Color(red: 0.259, green: 0.522, blue: 0.957)
    private static let rows: [(key: String, title: String, kind: String, service: String, symbol: String, color: Color, aliases: [String], ids: [String], prefixes: [String])] = [
        ("openai", "OpenAI", "codex", "Codex", "terminal", .primary, ["Codex", "ChatGPT", "OpenAI"], ["codex"], ["codex-"]),
        ("anthropic", "Anthropic", "claude", "Claude Code", "sparkle", Color(red: 0.73, green: 0.43, blue: 0.30), ["Claude Code", "Claude", "Anthropic"], ["claude"], ["claude-"]),
        ("xai", "xAI", "grok", "Grok Build", "bolt", .purple, ["Grok Build"], ["grok"], ["grok-build"]),
        ("xai", "xAI", "", "Grok Bot", "bubble.left.and.bubble.right", .indigo, ["Grok Bot", "GrokBot"], ["grok-bot"], []),
        ("cursor", "Cursor", "", "Cursor", "cursorarrow", .primary, ["Cursor"], ["cursor"], ["cursor-"]),
        ("google", "Google", "", "Gemini Web", "sparkles", googleBlue, ["Google", "Gemini", "Gemini Web"], ["gemini-web"], ["gemini-web-"]),
        ("google", "Google", "", "Gemini CLI", "chevron.left.forwardslash.chevron.right", googleBlue, ["Gemini CLI", "Antigravity CLI", "AG CLI"], ["gemini-cli"], ["gemini-cli-"]),
        ("google", "Google", "", "Gemini API", "cpu", googleBlue, ["Gemini API"], ["gemini-api"], ["gemini-api-"]),
        ("antigravity", "Antigravity", "", "Antigravity", "diamond", Color(red: 0.486, green: 0.227, blue: 0.929), ["Antigravity"], ["antigravity"], ["antigravity-"]),
        ("today", "TodayAI", "", "TodayAI", "sun.max", Color(red: 0.055, green: 0.647, blue: 0.914), ["TodayAI", "TodayAI 中国版", "TodayAI 全球版"], [], []),
        ("other", "其他", "snapshot", "通用 JSON 数据源", "externaldrive", .blue, [], [], [])
    ]

    public static func native(kind: String) -> (title: String, symbol: String, color: Color) {
        let row = rows.first { $0.kind == kind } ?? rows.last!
        return (row.service, row.symbol, row.color)
    }

    public static func groupTitle(_ key: String) -> String { rows.first { $0.key == key }?.title ?? "其他" }

    public static func presentation(kind: String, service: String, providerKey: @autoclosure () -> String) -> (symbol: String, color: Color) {
        let base = ProviderCatalog.splitNumberedLabel(service).base
        if let row = rows.first(where: { $0.aliases.contains(base) }) { return (row.symbol, row.color) }
        let key = providerKey()
        if let row = rows.first(where: { $0.key == key && $0.key != "other" }) { return (row.symbol, row.color) }
        let row = native(kind: kind)
        return (row.symbol, row.color)
    }

    public static func fallbackServiceLabel(sourceID: String) -> String {
        rows.first { $0.ids.contains(sourceID) || $0.prefixes.contains(where: sourceID.hasPrefix) }?.service ?? String(sourceID.prefix(64))
    }
}
