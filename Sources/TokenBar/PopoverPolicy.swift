import Foundation

enum StandaloneWindowPolicy {
    struct Sizing {
        let contentSize: CGSize
        let minimumFrameSize: CGSize
    }

    static func sizing(section: DashboardSection, available: CGSize) -> Sizing {
        let target = section == .accounts ? CGSize(width: 520, height: 720) : CGSize(width: 1020, height: 820)
        let bounds = CGSize(width: max(1, available.width - 40), height: max(1, available.height - 60))
        return Sizing(
            contentSize: CGSize(width: min(target.width, bounds.width), height: min(target.height, bounds.height)),
            minimumFrameSize: CGSize(width: min(440, bounds.width), height: min(500, bounds.height))
        )
    }

    static func reusesContent(isVisible: Bool, isMiniaturized: Bool) -> Bool {
        isVisible || isMiniaturized
    }

    static func countdownsPaused(isVisible: Bool, isMiniaturized: Bool, occlusionVisible: Bool) -> Bool {
        !isVisible || isMiniaturized || !occlusionVisible
    }
}

/// Hold the hosting surface while focus belongs to a pending confirmation, exporter, or user pin.
struct PopoverPolicy: Equatable {
    let signingInWithCode: Bool
    let fileExporterPresented: Bool
    var pinned: Bool = false

    var dismissesOnFocusLoss: Bool { !signingInWithCode && !fileExporterPresented && !pinned }
}

/// A new status item's window can be visible before macOS assigns its display.
/// An explicit launch request should never anchor the dashboard at (0, 0).
enum LaunchDashboard: Equatable {
    case wait, popover, window

    static func destination(visible: Bool, anchor: CGRect?, screen: CGRect?, timedOut: Bool) -> Self {
        if visible, let anchor, let screen, !anchor.isEmpty, screen.intersects(anchor) {
            return .popover
        }
        return timedOut ? .window : .wait
    }
}
