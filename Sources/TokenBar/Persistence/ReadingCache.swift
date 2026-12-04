import Foundation

/// One source binding owns both live data and display-only fallback metadata.
struct ReadingCache: Codable, Equatable {
    var sourceSignature: String
    var reading: AccountReading?
    var menu: MenuReadingCache?
    var email: RememberedAccountEmail?

    init(sourceSignature: String, reading: AccountReading? = nil, menu: MenuReadingCache? = nil,
         email: RememberedAccountEmail? = nil) {
        self.sourceSignature = sourceSignature
        self.reading = reading
        self.menu = menu
        self.email = email
    }

    // String keys keep encoding stable; UUID-keyed dictionaries encode as arrays.
    static let file = PersistenceFile<[String: ReadingCache]>(name: "reading-cache.json", schemaVersion: 1, validate: {
        guard $0.count <= 1_000, $0.keys.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }) else {
            throw PersistenceError.invalidFile
        }
    })
}
