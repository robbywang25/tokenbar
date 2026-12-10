import AppKit
import XCTest
import TokenBarWidgetShared
@testable import TokenBar

final class BrandLogoTests: XCTestCase {
    @MainActor
    func testStaleMenuValuesUseSecondaryTemplateAlphaWithoutChangingFreshRuns() throws {
        let title = MenuBarTitle(items: [
            .init(accountID: UUID(), prefix: "Codex", logo: nil, value: "~62%", freshness: .stale),
            .init(accountID: UUID(), prefix: "Claude", logo: nil, value: "80%"),
            .init(accountID: UUID(), prefix: "JSON", logo: nil, value: "—", freshness: .stale)
        ], showsAgentIcon: false)
        XCTAssertEqual(title.segments, [.staleValue("~62%"), .text(" · "), .text("80%"), .text(" · "), .text("—")])
        let text = title.attributed(font: .systemFont(ofSize: 13))
        let stale = try XCTUnwrap(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let fresh = try XCTUnwrap(text.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(stale.alphaComponent, 0.55, accuracy: 0.001)
        XCTAssertEqual(fresh.alphaComponent, 1)
    }

    func testAllSourceGlyphsMatchEmbeddedPathsAndStayInViewBox() throws {
        final class Reader: NSObject, XMLParserDelegate {
            var data: String?
            var viewBox: [Double]?
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
                if elementName == "path" { data = attributes["d"] }
                if elementName == "svg" { viewBox = attributes["viewBox"]?.split(separator: " ").compactMap { Double($0) } }
            }
        }
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/BrandLogos")
        for name in ["openai", "claude", "anthropic", "googlegemini", "antigravity"] {
            let reader = Reader(), parser = XMLParser(data: try Data(contentsOf: directory.appendingPathComponent(name + ".svg")))
            parser.delegate = reader
            XCTAssertTrue(parser.parse())
            XCTAssertEqual(try XCTUnwrap(reader.data), BrandLogoPaths.data[name])
            let viewBox = try XCTUnwrap(reader.viewBox)
            XCTAssertEqual(BrandLogoPaths.viewBoxes[name], viewBox)
            let path = try BrandLogo.path(name), bounds = path.boundingBoxOfPath
            XCTAssertFalse(path.isEmpty)
            XCTAssertGreaterThan(bounds.width, 0); XCTAssertGreaterThan(bounds.height, 0)
            XCTAssertGreaterThanOrEqual(bounds.minX, -0.002); XCTAssertGreaterThanOrEqual(bounds.minY, -0.002)
            XCTAssertLessThanOrEqual(bounds.maxX, viewBox[0] + viewBox[2] + 0.002); XCTAssertLessThanOrEqual(bounds.maxY, viewBox[1] + viewBox[3] + 0.002)
            // CGPath's element representation can be reconstructed without losing geometry.
            let copy = CGMutablePath()
            path.applyWithBlock { element in
                let element = element.pointee, p = element.points
                switch element.type {
                case .moveToPoint: copy.move(to: p[0])
                case .addLineToPoint: copy.addLine(to: p[0])
                case .addQuadCurveToPoint: copy.addQuadCurve(to: p[1], control: p[0])
                case .addCurveToPoint: copy.addCurve(to: p[2], control1: p[0], control2: p[1])
                case .closeSubpath: copy.closeSubpath()
                @unknown default: XCTFail("Unknown path element")
                }
            }
            XCTAssertEqual(copy.boundingBoxOfPath, bounds)
        }
    }

    func testAllPathCommandsAndRelativeVariants() throws {
        let absolute = try SVGPathParser.parse("M1 2 L3 2 H4 V3 C4 4 5 5 6 5 S8 4 9 5 Q10 6 11 5 T13 5 A2 2 0 0 1 15 7 Z")
        let relative = try SVGPathParser.parse("m1 2 l2 0 h1 v1 c0 1 1 2 2 2 s2 -1 3 0 q1 1 2 0 t2 0 a2 2 0 0 1 2 2 z")
        XCTAssertTrue(absolute == relative)
        XCTAssertFalse(try SVGPathParser.parse("M0 0 1 1 2 0z").isEmpty)
        XCTAssertFalse(try SVGPathParser.parse("M0 0a1 1 0 011 1").isEmpty)
        XCTAssertFalse(try SVGPathParser.parse("M1e-2-.5L.2+1").isEmpty)
        XCTAssertFalse(try SVGPathParser.parse("M0 0A1e-300 1e-300 0 0 1 1 1").isEmpty)
        for invalid in ["", "L0 0", "M0", "M0 0Z1 2", "Mnan 0", "M0 0A1 1 0 2 1 1 1", "M0 0C1e 1 2 2 3 3"] {
            XCTAssertThrowsError(try SVGPathParser.parse(invalid), invalid)
        }
    }

    func testPathCommandAndElementLimitsIncludeImplicitRepetitions() throws {
        for command in ["h1", " 1 0"] {
            let boundary = "M0 0" + String(repeating: command, count: 4_095)
            var count = 0
            try SVGPathParser.parse(boundary).applyWithBlock { _ in count += 1 }
            XCTAssertEqual(count, 4_096)
            XCTAssertThrowsError(try SVGPathParser.parse(boundary + command)) {
                guard case SVGPathParser.ParseError.invalidPath = $0 else { return XCTFail("Expected invalidPath, got \($0)") }
            }
        }
    }

    func testArcExpansionCountsEachGeneratedElement() throws {
        // Each large arc expands to four cubic elements; the move and lines fill the budget.
        let boundary = "M0 0" + String(repeating: "a1 1 0 1 1 1 0", count: 1_023) + "h1h1h1"
        var count = 0
        try SVGPathParser.parse(boundary).applyWithBlock { _ in count += 1 }
        XCTAssertEqual(count, 4_096)
        XCTAssertThrowsError(try SVGPathParser.parse(boundary + "h1"))
        XCTAssertThrowsError(try SVGPathParser.parse(boundary + "a1 1 0 1 1 1 0"))
    }

    func testCommandLimitIncludesArcsThatGenerateNoElementsAndCloseCommands() throws {
        for command in ["a1 1 0 0 1 0 0", "z"] {
            let boundary = "M0 0" + String(repeating: command, count: 4_095)
            XCTAssertNoThrow(try SVGPathParser.parse(boundary))
            XCTAssertThrowsError(try SVGPathParser.parse(boundary + command))
        }
    }

    @MainActor
    func testLogoImagesUseTemplateTintAndFontCapHeight() throws {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        for name in ["openai", "claude", "anthropic", "googlegemini", "antigravity"] {
            let image = try XCTUnwrap(BrandLogo.image(name, size: font.capHeight))
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size.height, font.capHeight)
            let bounds = try BrandLogo.path(name).boundingBoxOfPath
            XCTAssertEqual(image.size.width / image.size.height, bounds.width / bounds.height, accuracy: 0.001)
        }
        let title = MenuBarTitle(items: [.init(accountID: UUID(), prefix: "Codex", logo: "openai", value: "62%")], showsAgentIcon: true)
        let attachment = try XCTUnwrap(title.attributed(font: font).attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        XCTAssertEqual(attachment.bounds.minY, 0)
        XCTAssertEqual(attachment.bounds.height, font.capHeight)
    }

    func testLogoMappingAndUnsupportedTextFallback() {
        let catalog = ProviderCatalog.shared
        for label in ["Codex", "OpenAI Codex 2", "ChatGPT 2", "OpenAI"] {
            XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: label), "openai")
        }
        XCTAssertEqual(catalog.logo(kind: "codex", serviceLabel: nil), "openai")
        XCTAssertEqual(catalog.logo(kind: "claude", serviceLabel: nil), "claude")
        XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: "Claude Code 2"), "claude")
        XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: "Anthropic"), "anthropic")
        for label in ["Gemini CLI", "Gemini Web 2", "Gemini API"] {
            XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: label), "googlegemini")
        }
        XCTAssertEqual(catalog.logo(kind: "snapshot", serviceLabel: "Antigravity 2"), "antigravity")
        XCTAssertNil(catalog.logo(kind: "snapshot", serviceLabel: "Antigravity CLI 2"))
        for label in ["Grok", "xAI", "Cursor", "TodayAI", "AG CLI", "Custom JSON"] {
            XCTAssertNil(catalog.logo(kind: "snapshot", serviceLabel: label))
        }
    }

    func testLogoNumbersFollowTheDisplayPrefixAndDoNotMergeNumberedAccounts() {
        let a = UUID(), b = UUID(), c = UUID()
        let catalog = ProviderCatalog.shared
        func item(_ id: UUID, _ label: String, _ value: String) -> MenuBarTitle.Item {
            .init(accountID: id, prefix: catalog.displayPrefix(kind: "snapshot", serviceLabel: label),
                  logo: catalog.logo(kind: "snapshot", serviceLabel: label), value: value)
        }
        let items = [item(a, "OpenAI Codex 1", "73%"), item(a, "OpenAI Codex 1", "82%"),
                     item(b, "Codex 2", "40%"), item(c, "Claude", "95%")]
        XCTAssertEqual(MenuBarTitle(items: items, showsAgentIcon: true).segments,
                       [.logo("openai"), .text("1 "), .text("73%"), .text(" · "), .text("82%"),
                        .text(" · "), .logo("openai"), .text("2 "), .text("40%"),
                        .text(" · "), .logo("claude"), .text(" "), .text("95%")])
        // A changed display prefix starts a new run even if an account ID is reused.
        XCTAssertEqual(MenuBarTitle(items: [item(a, "Codex 1", "73%"), item(a, "Codex 2", "40%")], showsAgentIcon: true).segments,
                       [.logo("openai"), .text("1 "), .text("73%"), .text(" · "), .logo("openai"), .text("2 "), .text("40%")])
        XCTAssertEqual(item(a, "Claude", "95%").logoNumber, "")
        XCTAssertEqual(item(a, "TodayCN 2", "95%").logoNumber, "")
    }

    @MainActor
    func testAntigravityLargeViewBoxRendersAtTheOtherGlyphsVisualHeight() throws {
        XCTAssertEqual(BrandLogoPaths.viewBoxes["antigravity"], [0, 0, 180, 180])
        let image = try XCTUnwrap(BrandLogo.image("antigravity", size: 24))
        let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        var occupiedRows = Set<Int>()
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                occupiedRows.insert(y)
            }
        }
        XCTAssertGreaterThanOrEqual(occupiedRows.count, bitmap.pixelsHigh - 2)
        XCTAssertTrue(image.isTemplate)
    }

    @MainActor
    func testNumberedLogoUsesValueFontAndPreservesFullAccessibleTitleAndTooltip() throws {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let title = MenuBarTitle(items: [.init(accountID: UUID(), prefix: "Codex 2", logo: "openai", value: "73%")], showsAgentIcon: true)
        let attributed = title.attributed(font: font)
        XCTAssertEqual(attributed.string, "\u{fffc}2 73%")
        XCTAssertEqual(attributed.attribute(.font, at: 1, effectiveRange: nil) as? NSFont, font)
        XCTAssertEqual(attributed.attribute(.font, at: 3, effectiveRange: nil) as? NSFont, font)

        let suite = "TokenBarTests.BrandLogo." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = AppStore(directory: directory, startTimers: false, defaults: defaults)
        let account = AccountConfig(provider: .snapshot, name: "Synthetic", method: .snapshotFile,
                                    location: "/synthetic/unused.json", serviceLabel: "Codex 2")
        let now = Date()
        store.accounts = [account]
        store.now = now
        store.setReading(AccountReading(status: .connected, checkedAt: now, lastSuccessAt: now,
                                        windows: [QuotaWindow(id: "weekly", label: "每周", remainingPercent: 73)]), for: account)
        store.menuQuotaSelection = [MenuQuotaMetric.selectionID(accountID: account.id, windowID: "weekly")]
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().accessibilityTitle, "Codex 2 73%")
        XCTAssertTrue(store.menuBarPresenter.statusItemSnapshot().toolTip.contains("Codex 2"))
        XCTAssertEqual(store.menuBarPresenter.statusItemSnapshot().title.segments, [.logo("openai"), .text("2 "), .text("73%")])
    }

    func testCompositionDeduplicatesOnlyConsecutiveAccountRunsAndOffHasPlainValues() {
        let a = UUID(), b = UUID()
        let items: [MenuBarTitle.Item] = [
            .init(accountID: a, prefix: "Codex", logo: "openai", value: "62%"),
            .init(accountID: a, prefix: "Codex", logo: "openai", value: "80%"),
            .init(accountID: b, prefix: "Grok", logo: nil, value: "94%"),
            .init(accountID: a, prefix: "Codex", logo: "openai", value: "20%")]
        XCTAssertEqual(MenuBarTitle(items: items, showsAgentIcon: true).segments,
                       [.logo("openai"), .text(" "), .text("62%"), .text(" · "), .text("80%"),
                        .text(" · "), .text("Grok "), .text("94%"), .text(" · "), .logo("openai"), .text(" "), .text("20%")])
        XCTAssertEqual(MenuBarTitle(items: items, showsAgentIcon: false).segments,
                       [.text("62%"), .text(" · "), .text("80%"), .text(" · "), .text("94%"), .text(" · "), .text("20%")])
    }
}
