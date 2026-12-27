import Foundation

/// A value snapshot returned by the file loader; it carries no workspace state.
struct GodSyncJournalLoad: Sendable {
    var journal = GodSyncJournal()
    var existed = false
    var failed = false
    var removedLocalMenuRecords = false
}

enum GodSyncJournalLoader {
    static let maximumBytes = 64 * 1024 * 1024

    static func load(_ file: URL) -> GodSyncJournalLoad {
        do {
            guard FileManager.default.fileExists(atPath: file.path) else { return GodSyncJournalLoad() }
            let properties = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                  (properties.fileSize ?? Int.max) <= maximumBytes else { throw GodError.storage }
            let bytes = try Data(contentsOf: file)
            guard bytes.count <= maximumBytes else { throw GodError.storage }
            var journal = try JSONDecoder().decode(GodSyncJournal.self, from: bytes)
            let removed = journal.discardLocalMenuRecords()
            try journal.remote.validate()
            return GodSyncJournalLoad(journal: journal, existed: true, removedLocalMenuRecords: removed)
        } catch {
            return GodSyncJournalLoad(failed: true)
        }
    }
}
