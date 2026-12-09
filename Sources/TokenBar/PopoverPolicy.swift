import Foundation

enum StandaloneWindowPolicy {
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

@MainActor
func menuPanelDismissesOnFocusLoss(_ authentication: GodAuthentication, presentationActive: Bool = false, pinned: Bool = false) -> Bool {
    PopoverPolicy(signingInWithCode: authentication.isSigningIn && !(authentication.userCode ?? "").isEmpty,
                  fileExporterPresented: presentationActive, pinned: pinned).dismissesOnFocusLoss
}
