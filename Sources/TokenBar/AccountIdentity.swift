import Foundation
import CryptoKit

enum AccountIdentity {
    enum Provenance: String {
        case verified, locationFallback
    }

    static func verifiedKey(provider: String, accountID: String) -> String {
        provider.lowercased() + ":verified:" + ProviderClient.identity(provider: provider, accountID: accountID)
    }

    static func locationKey(provider: String, location: String) -> String {
        provider.lowercased() + ":locationFallback:" + SHA256.hash(data: Data(location.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func provenance(of key: String) -> Provenance? {
        let fields = key.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[2].range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
        return Provenance(rawValue: String(fields[1]))
    }

    static func historyDigest(for key: String) -> String? {
        // Sync epochs must retain provenance too; an ambiguous legacy digest
        // must not inherit a new verified identity's history.
        if provenance(of: key) != nil {
            return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return key.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil ? key : nil
    }

    static func conflicts(_ previous: String, _ current: String) -> Bool {
        // An unprefixed legacy digest may identify a token, an account or a slot.
        // Neither a matching UUID nor a location proves which account owned it.
        previous != current
    }
}

enum AccountEmail {
    static func validated(_ value: String?) -> String? {
        guard let value, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let email = value.trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty, email.count <= 254,
              email.range(of: "^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\\.[A-Za-z]{2,63}$", options: .regularExpression) != nil else { return nil }
        return email
    }

    static func sourceSignature(_ account: AccountConfig) -> String {
        let fields = [account.provider.rawValue, account.method.rawValue, account.location,
                      account.sourceAccountID, account.sshHost ?? "", account.sshUseSudo == true ? "sudo" : "user"]
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Display metadata only. A saved email does not make an old balance current.
struct RememberedAccountEmail: Codable, Equatable {
    var email: String
    var sourceSignature: String
    var identityKey: String?
    var resetHistoryIdentity: String? = nil

    func conflicts(with reading: AccountReading) -> Bool {
        if let old = identityKey, let current = reading.identityKey, AccountIdentity.conflicts(old, current) { return true }
        // A slot-derived identity key can stay unchanged when its owner changes.
        // Legacy labels without an epoch cannot identify an explicit new epoch.
        if let current = reading.resetHistoryIdentity, resetHistoryIdentity != current { return true }
        return false
    }
}
