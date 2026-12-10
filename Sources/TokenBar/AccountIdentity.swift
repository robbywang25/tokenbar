import Foundation
import CryptoKit

extension Digest {
    var hexString: String {
        let alphabet: StaticString = "0123456789abcdef"
        let byteCount = Self.byteCount
        return String(unsafeUninitializedCapacity: byteCount * 2) { buffer in
            alphabet.withUTF8Buffer { hex in
                var offset = 0
                for byte in self {
                    buffer[offset] = hex[Int(byte >> 4)]
                    buffer[offset + 1] = hex[Int(byte & 0x0f)]
                    offset += 2
                }
                return offset
            }
        }
    }
}

enum AccountIdentity {
    enum Provenance: String {
        case verified, locationFallback
    }

    static func verifiedKey(provider: String, accountID: String) -> String {
        provider.lowercased() + ":verified:" + ProviderClient.identity(provider: provider, accountID: accountID)
    }

    static func locationKey(provider: String, location: String) -> String {
        provider.lowercased() + ":locationFallback:" + SHA256.hash(data: Data(location.utf8)).hexString
    }

    static func provenance(of key: String) -> Provenance? {
        let fields = key.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[2].count == 64,
              fields[2].utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return nil }
        return Provenance(rawValue: String(fields[1]))
    }

    static func historyDigest(for key: String) -> String? {
        // Sync epochs must retain provenance too; an ambiguous legacy digest
        // must not inherit a new verified identity's history.
        if provenance(of: key) != nil {
            return SHA256.hash(data: Data(key.utf8)).hexString
        }
        let isHex64 = key.count == 64 && key.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
        return isHex64 ? key : nil
    }

    static func conflicts(_ previous: String, _ current: String) -> Bool {
        // An unprefixed legacy digest may identify a token, an account or a slot.
        // Neither a matching UUID nor a location proves which account owned it.
        previous != current
    }
}

enum AccountEmail {
    private struct SignatureKey: Hashable {
        let provider: String
        let method: String
        let location: String
        let sourceAccountID: String
        let sshHost: String
        let sshRole: String
    }

    private static let signatureLock = NSLock()
    private static var signatureCache: [SignatureKey: String] = [:]

    static let validationExpression = try! NSRegularExpression(
        pattern: "^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\\.[A-Za-z]{2,63}$"
    )

    static func validated(_ value: String?) -> String? {
        guard let value, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let email = value.trimmingCharacters(in: .whitespaces)
        guard !email.isEmpty, email.count <= 254,
              validationExpression.firstMatch(in: email, range: NSRange(email.startIndex..., in: email)) != nil else { return nil }
        return email
    }

    static func sourceSignature(_ account: AccountConfig) -> String {
        let key = SignatureKey(
            provider: account.provider.rawValue,
            method: account.method.rawValue,
            location: account.location,
            sourceAccountID: account.sourceAccountID,
            sshHost: account.sshHost ?? "",
            sshRole: account.sshUseSudo == true ? "sudo" : "user"
        )
        signatureLock.lock()
        if let cached = signatureCache[key] {
            signatureLock.unlock()
            return cached
        }
        signatureLock.unlock()

        let fields = [key.provider, key.method, key.location, key.sourceAccountID, key.sshHost, key.sshRole]
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        let digest = SHA256.hash(data: data).hexString

        signatureLock.lock()
        if signatureCache.count >= 1_024 { signatureCache.removeAll(keepingCapacity: true) }
        signatureCache[key] = digest
        signatureLock.unlock()
        return digest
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
