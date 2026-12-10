import Foundation

/// A catalog supplied by the authenticated workspace, never a snapshot-file reader.
struct CloudQuotaSource: QuotaProvider {
    static let kind = ProviderKind.snapshot
    static let godID = UUID(uuidString: "3F7249E6-0318-4B72-B0F2-A13665A48747")!
    static let sharedID = UUID(uuidString: "17E044E1-9BB1-4E35-B15B-324B149629DE")!
    static let stableIDs: Set<UUID> = [godID, sharedID]
    var source: SnapshotSource
    var catalog: SnapshotCatalog? {
        didSet { entriesByID = Self.index(catalog) }
    }
    private(set) var entriesByID: [String: SnapshotCatalog.Entry]

    init(source: SnapshotSource, catalog: SnapshotCatalog? = nil) {
        self.source = source
        self.catalog = catalog
        entriesByID = Self.index(catalog)
    }

    private static func index(_ catalog: SnapshotCatalog?) -> [String: SnapshotCatalog.Entry] {
        Dictionary((catalog?.entries ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func fetchCatalog() throws -> SnapshotCatalog {
        guard let catalog else { throw ProviderError.unavailable }
        return catalog
    }

    func fetch(_ account: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading {
        guard let entry = entriesByID[account.sourceAccountID] else {
            throw ProviderError.unavailable
        }
        return entry.reading
    }

    static func profileSources(directory: URL) -> [CloudQuotaSource] {
        [(godID, "God 工作台", "god-quotas.json"), (sharedID, "已同步账号", "synced-quotas.json")].map { id, name, file in
            // Retain the legacy binding signature so cached accounts and history stay attached.
            CloudQuotaSource(source: SnapshotSource(connection: AccountConfig(id: id, provider: .snapshot, name: name,
                method: .snapshotFile, location: directory.appendingPathComponent(file).path)))
        }
    }
}

extension AppStore {
    static let cloudSourcesFile = PersistenceFile<[SnapshotSource]>(name: "cloud-sources.json", validate: {
        guard $0.count <= 2, Set($0.map(\.id)).count == $0.count,
              $0.allSatisfy({ CloudQuotaSource.stableIDs.contains($0.id) }) else { throw PersistenceError.invalidFile }
    })

    static let cloudRelayImportsFile = PersistenceFile<Set<UUID>>(name: "cloud-relay-imports.json", maximumBytes: 1_024, validate: {
        guard $0.isSubset(of: CloudQuotaSource.stableIDs) else { throw PersistenceError.invalidFile }
    })

    func installCloudSources(_ sources: [CloudQuotaSource]) {
        cloudQuotaSources = Dictionary(sources.map { ($0.source.id, $0) }, uniquingKeysWith: { _, last in last })
        guard !sources.isEmpty else { return }
        godSourceID = CloudQuotaSource.godID; syncedSourceID = CloudQuotaSource.sharedID
        var descriptors: [SnapshotSource] = []
        var canImport = true
        switch persistence.load(Self.cloudSourcesFile) {
        case .loaded(let saved): descriptors = saved
        case .missing:
            switch persistence.load(PersistenceFile<[SnapshotSource]>(name: "snapshot-sources.json")) {
            case .loaded(let legacy): descriptors = legacy.filter { CloudQuotaSource.stableIDs.contains($0.id) }
            case .missing: break
            case .unreadable: canImport = false
            }
        case .unreadable:
            canImport = false
            setIssue(.snapshotSourcesUnreadable, "云来源设置未能读取，原文件已保留。")
        }
        for var cloud in sources {
            if let saved = descriptors.first(where: { $0.id == cloud.source.id }) { cloud.source = saved }
            cloudQuotaSources[cloud.source.id] = cloud
            snapshotSources.removeAll { $0.id == cloud.source.id }
            snapshotSources.append(cloud.source)
        }
        guard canImport else { return }
        var completed: Set<UUID>
        switch persistence.load(Self.cloudRelayImportsFile) {
        case .loaded(let saved): completed = saved
        case .missing: completed = []
        case .unreadable:
            setIssue(.snapshotSourcesUnreadable, "旧云读数导入记录未能读取，原文件已保留。")
            return
        }
        var failed = false
        for cloud in sources where !completed.contains(cloud.source.id) {
            do {
                let file = cloud.source.id == CloudQuotaSource.godID ? "god-quotas.json" : "synced-quotas.json"
                switch persistence.load(PersistenceFile<SyncJSON>(name: file, maximumBytes: ProviderClient.maximumBytes)) {
                case .missing: break
                case .loaded(let legacy):
                    let data = try JSONEncoder().encode(legacy)
                    try feedCloudSnapshot(data, sourceID: cloud.source.id)
                case .unreadable: throw PersistenceError.unreadable
                }
                try persistence.save(snapshotSources.filter { CloudQuotaSource.stableIDs.contains($0.id) }, to: Self.cloudSourcesFile)
                // Settings are not a receipt; acknowledge each relay only after its data is durable.
                let updated = completed.union([cloud.source.id])
                try persistence.save(updated, to: Self.cloudRelayImportsFile)
                completed = updated
            } catch { failed = true }
        }
        if failed { setIssue(.snapshotSourcesUnreadable, "旧云读数未能完整导入，原文件已保留。") }
    }

    func feedCloudSnapshot(_ data: Data, sourceID: UUID) throws {
        guard cloudQuotaSources[sourceID] != nil else { throw GodError.invalidResponse }
        try storePersistence.requireWritableAccounts()
        guard let source = snapshotSources.first(where: { $0.id == sourceID }) else { throw GodError.invalidResponse }
        guard source.discoversAccounts || accounts.contains(where: { $0.snapshotSourceID == sourceID && $0.enabled }) else {
            cloudQuotaSources[sourceID]?.catalog = nil
            return
        }
        let catalog = try SnapshotCatalog.parse(data, source: SnapshotSource.locationKey(source.connection), at: Date())
        cloudQuotaSources[sourceID]?.catalog = catalog
        try storeCloudSync.importCloudCatalog(catalog, sourceID: sourceID)
    }

    func setCloudCatalog(_ catalog: SnapshotCatalog?, sourceID: UUID) {
        cloudQuotaSources[sourceID]?.catalog = catalog
    }
}
