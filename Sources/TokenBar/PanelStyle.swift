import AppKit
import SwiftUI

/// Semantic panel colors. AppKit resolves them for the window's appearance,
/// including previews and windows with a local dark-mode override.
enum PanelStyle {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let background = adaptive(0xF3F5F6, 0x17191B)
    static let surface = adaptive(0xFFFFFF, 0x232629)
    static let secondarySurface = adaptive(0xEEF1F2, 0x303438)
    static let border = adaptive(0xE0E5E7, 0x393E41)
    static let tint = adaptive(0x007663, 0x61DEC2)
    static let healthy = adaptive(0x13834B, 0x59D893)
    static let caution = adaptive(0xAF5A00, 0xFFB452)
    static let low = adaptive(0xC43741, 0xFF737A)
}

extension View {
    func tokenSurface(padding: CGFloat = 12, radius: CGFloat = 12) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self.padding(padding)
            .background(PanelStyle.surface, in: shape)
            .overlay { shape.strokeBorder(PanelStyle.border, lineWidth: 0.75).allowsHitTesting(false) }
    }
}
