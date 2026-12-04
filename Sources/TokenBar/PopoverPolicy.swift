import Foundation

/// Hold the hosting surface while focus belongs to a pending confirmation or exporter.
struct PopoverPolicy: Equatable {
    let signingInWithCode: Bool
    let fileExporterPresented: Bool

    var dismissesOnFocusLoss: Bool { !signingInWithCode && !fileExporterPresented }
}

@MainActor
func menuPanelDismissesOnFocusLoss(_ authentication: GodAuthentication, presentationActive: Bool = false) -> Bool {
    PopoverPolicy(signingInWithCode: authentication.isSigningIn && !(authentication.userCode ?? "").isEmpty,
                  fileExporterPresented: presentationActive).dismissesOnFocusLoss
}
