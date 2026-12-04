import Foundation

/// Keeps the existing defaults keys and avoids redundant preference writes.
final class PreferenceStore {
    let defaults: UserDefaults

    init(_ defaults: UserDefaults) { self.defaults = defaults }
    convenience init(defaults: UserDefaults) { self.init(defaults) }

    func stringArray(forKey key: String) -> [String]? { defaults.stringArray(forKey: key) }
    func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    func data(forKey key: String) -> Data? { defaults.data(forKey: key) }
    func double(forKey key: String) -> Double { defaults.double(forKey: key) }
    func object(forKey key: String) -> Any? { defaults.object(forKey: key) }
    func bool(forKey key: String) -> Bool { defaults.bool(forKey: key) }

    func set(_ value: Any?, forKey key: String) {
        if let previous = defaults.object(forKey: key) as? NSObject, let value = value as? NSObject,
           previous.isEqual(value) { return }
        defaults.set(value, forKey: key)
    }

    func removeObject(forKey key: String) {
        guard defaults.object(forKey: key) != nil else { return }
        defaults.removeObject(forKey: key)
    }
}
