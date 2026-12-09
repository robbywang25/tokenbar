import AppKit
import TokenBarWidgetShared

struct MenuBarTitle {
    struct Item {
        let accountID: UUID
        let prefix: String
        let logo: String?
        let value: String
        var freshness: FreshnessLevel = .fresh
        // The display prefix has already applied the catalog's preserveNumber rule.
        var logoNumber: String { ProviderCatalog.splitNumberedLabel(prefix).suffix.trimmingCharacters(in: .whitespaces) }
    }
    enum Segment: Equatable {
        case text(String)
        case staleValue(String)
        case logo(String)
    }
    let segments: [Segment]

    init(items: [Item], showsAgentIcon: Bool) {
        guard !items.isEmpty else { segments = [.text("—")]; return }
        var result: [Segment] = [], previousAccount: UUID?, previousPrefix: String?, previousLogo: String?
        for (index, item) in items.enumerated() {
            if index > 0 { result.append(.text(" · ")) }
            if showsAgentIcon && (previousAccount != item.accountID || previousPrefix != item.prefix || previousLogo != item.logo) {
                if let logo = item.logo, BrandLogoPaths.data[logo] != nil { result.append(.logo(logo)); result.append(.text(item.logoNumber + " ")) }
                else { result.append(.text(item.prefix + " ")) }
            }
            result.append(item.freshness == .stale && item.value != "—" ? .staleValue(item.value) : .text(item.value))
            previousAccount = item.accountID; previousPrefix = item.prefix; previousLogo = item.logo
        }
        segments = result
    }

    func attributed(font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        for segment in segments {
            switch segment {
            case .text(let text):
                result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black]))
            case .staleValue(let text):
                // Template images use alpha, so preserve secondary contrast when AppKit tints the run.
                result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black.withAlphaComponent(0.55)]))
            case .logo(let name):
                guard let image = BrandLogo.image(name, size: font.capHeight) else { continue }
                let attachment = NSTextAttachment()
                attachment.image = image
                // Attachments share the text baseline; the icon occupies the capitals' box.
                attachment.bounds = NSRect(x: 0, y: 0, width: image.size.width, height: font.capHeight)
                result.append(NSAttributedString(attachment: attachment))
            }
        }
        return result
    }

    /// Template the whole run so AppKit tints logos and digits together on press.
    @MainActor func install(on button: NSStatusBarButton, accessibilityTitle: String) {
        let font = button.font ?? .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let title = attributed(font: font)
        let measured = title.size()
        let size = NSSize(width: ceil(measured.width), height: ceil(max(measured.height, font.ascender - font.descender)))
        let image = NSImage(size: size, flipped: false) { bounds in
            title.draw(at: NSPoint(x: 0, y: (bounds.height - measured.height) / 2))
            return true
        }
        image.isTemplate = true
        button.title = ""
        button.image = image
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(accessibilityTitle)
    }
}

enum BrandLogo {
    private struct ImageKey: Hashable {
        let name: String
        let millipoints: Int
    }
    private static let pathLock = NSLock()
    private static var parsedPaths: [String: CGPath] = [:]
    private static var renderedImages: [ImageKey: NSImage] = [:]

    static func path(_ name: String) throws -> CGPath {
        guard let data = BrandLogoPaths.data[name] else { throw SVGPathParser.ParseError.invalidPath }
        pathLock.lock()
        if let cached = parsedPaths[name] {
            pathLock.unlock()
            return cached
        }
        pathLock.unlock()
        let parsed = try SVGPathParser.parse(data)
        pathLock.lock()
        parsedPaths[name] = parsed
        pathLock.unlock()
        return parsed
    }

    static func image(_ name: String, size: CGFloat) -> NSImage? {
        guard size > 0 else { return nil }
        let key = ImageKey(name: name, millipoints: Int((size * 1_000).rounded()))
        pathLock.lock()
        if let cached = renderedImages[key] {
            pathLock.unlock()
            return cached
        }
        pathLock.unlock()

        guard let path = try? path(name) else { return nil }
        guard let box = BrandLogoPaths.viewBoxes[name], box.count == 4 else { return nil }
        let viewBox = CGRect(x: box[0], y: box[1], width: box[2], height: box[3])
        let bounds = path.boundingBoxOfPath.intersection(viewBox)
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return nil }
        // Trim the source canvas so inset marks have the same visual cap height.
        let scale = size / bounds.height
        let image = NSImage(size: NSSize(width: bounds.width * scale, height: size), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.black.cgColor)
            context.translateBy(x: 0, y: size)
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            context.addPath(path)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        pathLock.lock()
        if renderedImages.count >= 64 { renderedImages.removeAll(keepingCapacity: true) }
        renderedImages[key] = image
        pathLock.unlock()
        return image
    }
}
