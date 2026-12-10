import Foundation

/// One source binding owns both live data and display-only fallback metadata.
struct ReadingCache: Codable, Equatable {
    var sourceSignature: String
    var reading: AccountReading? {
        didSet { readingRevision = UUID() }
    }
    var menu: MenuReadingCache?
    var email: RememberedAccountEmail?

    // Runtime-only identity: metadata writes preserve it; every reading mutation
    // changes it, including nested value-type corrections with unchanged dates.
    private(set) var readingRevision = UUID()

    enum CodingKeys: String, CodingKey { case sourceSignature, reading, menu, email }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sourceSignature == rhs.sourceSignature && lhs.reading == rhs.reading &&
            lhs.menu == rhs.menu && lhs.email == rhs.email
    }

    // String keys keep encoding stable; UUID-keyed dictionaries encode as arrays.
    static let file = PersistenceFile<[String: ReadingCache]>(name: "reading-cache.json", schemaVersion: 1, validate: {
        guard $0.count <= 1_000, $0.keys.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }) else {
            throw PersistenceError.invalidFile
        }
    })
}
