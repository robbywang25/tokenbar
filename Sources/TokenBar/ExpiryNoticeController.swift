import AppKit
import SwiftUI

enum ExpiryNoticeLayout {
    static func width(in visibleFrame: NSRect) -> CGFloat {
        max(0, min(318, visibleFrame.width - 24))
    }

    static func frame(below anchor: NSRect, in visibleFrame: NSRect, measuredHeight: CGFloat) -> NSRect {
        // Measure at the final width and keep every wrapped line, even above 148pt.
        let size = NSSize(width: width(in: visibleFrame), height: max(72, ceil(measuredHeight)))
        let margin = min(12, visibleFrame.width / 2)
        let x = min(max(anchor.midX - size.width / 2, visibleFrame.minX + margin), visibleFrame.maxX - size.width - margin)
        return NSRect(x: x, y: anchor.minY - size.height - 6, width: size.width, height: size.height)
    }
}

/// A short, non-activating callout anchored to the status item, never Notification Center.
/// Clicking the callout opens TokenBar instead of clicking through; clicking × dismisses it.
@MainActor
final class ExpiryNoticeController {
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    var onSelect: (() -> Void)?
    var isVisible: Bool { panel?.isVisible == true }

    func show(_ notice: ExpiryNotice, below anchor: NSRect, on screen: NSScreen) {
        show(
            AnyView(ExpiryNoticeView(notice: notice, onOpen: { [weak self] in
                let action = self?.onSelect
                self?.dismissImmediately()
                action?()
            }, onDismiss: { [weak self] in
                self?.dismissImmediately()
            })),
            below: anchor,
            on: screen
        )
    }

    func show(title: String, message: String, below anchor: NSRect, on screen: NSScreen) {
        let content = NoticeBannerSurface(onOpen: { [weak self] in
            let action = self?.onSelect
            self?.dismissImmediately()
            action?()
        }, onDismiss: { [weak self] in
            self?.dismissImmediately()
        }) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        show(AnyView(content), below: anchor, on: screen)
    }

    private func show(_ content: AnyView, below anchor: NSRect, on screen: NSScreen) {
        dismissImmediately()
        let width = ExpiryNoticeLayout.width(in: screen.visibleFrame)
        let host = Self.makeHost(content, width: width)
        let measured = host.fittingSize
        let target = ExpiryNoticeLayout.frame(below: anchor, in: screen.visibleFrame, measuredHeight: measured.height)
        host.frame = NSRect(origin: .zero, size: target.size)
        let panel = NSPanel(contentRect: target.offsetBy(dx: 0, dy: 8), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.contentView = host
        panel.alphaValue = 0
        self.panel = panel
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
        dismissTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) }
            catch { return }
            guard let self, self.panel === panel else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
                panel.animator().alphaValue = 0
            } completionHandler: { panel.orderOut(nil) }
        }
    }

    static func makeHost(_ content: AnyView, width: CGFloat) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(content.frame(width: width)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 92)
        return host
    }

    func dismissImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct NoticeBannerSurface<Content: View>: View {
    let onOpen: () -> Void
    let onDismiss: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onOpen) {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭提示")
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.08)))
    }
}

struct ExpiryNoticeView: View {
    let notice: ExpiryNotice
    var onOpen: () -> Void = {}
    var onDismiss: () -> Void = {}

    var body: some View {
        NoticeBannerSurface(onOpen: onOpen, onDismiss: onDismiss) {
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.accountName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(notice.accountName)
                HStack(spacing: 6) {
                    Text("可用余量 \(notice.remainingPercent.formatted(.number.precision(.fractionLength(0...1))))%")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.orange)
                    Text("· \(timeRemaining)后重置")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                }
                Text("\(notice.serviceLabel) · \(notice.windowLabel)")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(notice.accountName)，\(notice.serviceLabel)，\(notice.windowLabel)，剩余 \(notice.remainingPercent.formatted(.number.precision(.fractionLength(0...1))))%，\(timeRemaining)后重置")
        }
    }

    private var timeRemaining: String {
        let minutes = max(1, Int(ceil(notice.resetsAt.timeIntervalSinceNow / 60)))
        if minutes >= 60 { return "约 \(Int(ceil(Double(minutes) / 60))) 小时" }
        return "约 \(minutes) 分钟"
    }
}
