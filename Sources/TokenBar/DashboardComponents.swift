import SwiftUI

/// An intervening refresh can temporarily remove rows while a detail page is
/// open. AppKit clamps the scroll offset when the document shrinks. Remember the
/// actual offset only for that round trip, never across windows or profiles.
@MainActor
final class DashboardScrollPosition {
    private weak var anchor: NSView?
    private var origin: CGPoint?

    func remember() { origin = anchor?.enclosingScrollView?.documentVisibleRect.origin }

    func restore() {
        defer { origin = nil }
        guard let origin, let scroll = anchor?.enclosingScrollView else { return }
        let clip = scroll.contentView
        let bounds = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size))
        clip.scroll(to: bounds.origin)
        scroll.reflectScrolledClipView(clip)
    }

    struct Anchor: NSViewRepresentable {
        let position: DashboardScrollPosition
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            position.anchor = view
            return view
        }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}

struct DashboardNavigation: View {
    @Binding var section: DashboardSection

    var body: some View {
        HStack(spacing: 1) {
            tab(.accounts, title: "账号", description: "账号额度", key: "1")
            tab(.calendar, title: "日历", description: "重置日历", key: "2")
            tab(.analysis, title: "分析", description: "用量分析", key: "3")
        }
        .padding(3)
        .background(PanelStyle.secondarySurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("查看内容")
    }

    private func tab(_ value: DashboardSection, title: String, description: String, key: KeyEquivalent) -> some View {
        let selected = section == value
        return Button { section = value } label: {
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? PanelStyle.tint : .secondary)
                .frame(width: 46, height: 23)
                .background(selected ? PanelStyle.surface : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key)
        .accessibilityLabel(description)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(description + " (⌘" + String(key.character) + ")")
    }
}

/// Every provider remains an eager scroll target. Wide windows can use up
/// to three columns without losing the stable order of the compact list.
struct DashboardCardLayout: Layout {
    private let gap: CGFloat = 8

    static func columnCount(width: CGFloat) -> Int {
        width >= 1200 ? 3 : width >= 800 ? 2 : 1
    }

    private func layout(width: CGFloat, subviews: Subviews) -> (height: CGFloat, frames: [CGRect]) {
        let count = Self.columnCount(width: width)
        let itemWidth = max(0, (width + gap) / CGFloat(count) - gap)
        let proposal = ProposedViewSize(width: itemWidth, height: nil)
        var frames: [CGRect] = []
        var y: CGFloat = 0
        var height: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let column = index % count
            if index > 0 && column == 0 {
                y += height + gap
                height = 0
            }
            let itemHeight = subview.sizeThatFits(proposal).height
            height = max(height, itemHeight)
            frames.append(CGRect(x: CGFloat(column) * (itemWidth + gap), y: y, width: itemWidth, height: itemHeight))
        }
        return (y + height, frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 408
        return CGSize(width: width, height: layout(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, layout(width: bounds.width, subviews: subviews).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct ProviderHeading: View {
    let group: DashboardAccountGroup
    let collapsed: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 10).foregroundStyle(.secondary)
                Text(group.title).font(.system(size: 13, weight: .semibold))
                Text(group.accounts.count.formatted())
                    .font(.system(size: 10, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                Spacer(minLength: 4)
                if group.freshCount < group.accounts.count {
                    Text("\(group.freshCount) / \(group.accounts.count) 实时")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 3).frame(height: 23).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(group.title)，\(group.accounts.count) 个账号")
        .accessibilityValue("\(group.freshCount) 个实时")
        .accessibilityHint(collapsed ? "展开服务商" : "收起服务商")
        .accessibilityAddTraits(.isHeader)
        .help(collapsed ? "展开服务商" : "收起服务商")
    }
}
