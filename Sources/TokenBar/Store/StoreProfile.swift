import Foundation

/// Profile boundaries keep local data and each God subject independently owned.
@MainActor
struct StoreProfile {
    let directory: URL
    let defaults: UserDefaults
    var cloudSources: [CloudQuotaSource] = []
    var waitForInitialCloudApply = false
    var beforeSourceRefresh: ((UUID) async -> ProviderError?)? = nil
    var onSavedStateChange: (() -> Void)? = nil
}
