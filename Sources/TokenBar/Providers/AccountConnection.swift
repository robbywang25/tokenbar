import Foundation
import TokenBarWidgetShared

enum CredentialLocation: Hashable, Sendable {
    case file(String)
    case keychain(service: String, account: String?)

    var identityLocation: String {
        switch self {
        case .file(let path):
            let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).standardizedFileURL
            return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        case .keychain(let service, let account): return "keychain:" + service + "\u{0}" + (account.map { "account:" + $0 } ?? "")
        }
    }
}

enum AccountConnection: Equatable {
    case codex(CredentialLocation)
    case claude(CredentialLocation)
    case grok(cliPath: String)
    case snapshotFile(path: String)
    case snapshotURL(url: URL)
    case snapshotSSH(host: String, path: String, sudo: Bool)
}

extension AccountConfig {
    var connection: AccountConnection {
        get throws {
            func filePath() throws -> String {
                guard location.utf8.count <= 4_096,
                      location.rangeOfCharacter(from: .controlCharacters) == nil else { throw ProviderError.invalidConfiguration }
                let path = NSString(string: location).expandingTildeInPath
                guard path.hasPrefix("/"), path.utf8.count <= 4_096,
                      !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw ProviderError.invalidConfiguration
                }
                return path
            }
            func credential() throws -> CredentialLocation {
                if method == .localFile { return .file(try filePath()) }
                guard method == .keychain, !location.isEmpty, location.utf8.count <= 1_024,
                      location.rangeOfCharacter(from: .controlCharacters) == nil else { throw ProviderError.invalidConfiguration }
                return .keychain(service: location, account: nil)
            }
            switch provider {
            case .codex: return .codex(try credential())
            case .claude: return .claude(try credential())
            case .grok:
                guard method == .grokCLI else { throw ProviderError.invalidConfiguration }
                return .grok(cliPath: try filePath())
            case .snapshot:
                switch method {
                case .snapshotFile: return .snapshotFile(path: try filePath())
                case .snapshotURL: return .snapshotURL(url: try ProviderClient.validatedURL(location))
                case .snapshotSSH:
                    _ = try ProviderClient.buildSSHArguments(host: sshHost ?? "", path: location, useSudo: sshUseSudo == true)
                    return .snapshotSSH(host: sshHost ?? "", path: location, sudo: sshUseSudo == true)
                default: throw ProviderError.invalidConfiguration
                }
            }
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        provider = try values.decode(ProviderKind.self, forKey: .provider)
        name = try values.decode(String.self, forKey: .name)
        method = try values.decode(ConnectionMethod.self, forKey: .method)
        location = try values.decode(String.self, forKey: .location)
        sourceAccountID = try values.decodeIfPresent(String.self, forKey: .sourceAccountID) ?? ""
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        sshHost = try values.decodeIfPresent(String.self, forKey: .sshHost)
        sshUseSudo = try values.decodeIfPresent(Bool.self, forKey: .sshUseSudo)
        serviceLabel = try values.decodeIfPresent(String.self, forKey: .serviceLabel)
        snapshotSourceID = try values.decodeIfPresent(UUID.self, forKey: .snapshotSourceID)
        cloudAccountID = try values.decodeIfPresent(String.self, forKey: .cloudAccountID)
        displayOrder = try values.decodeIfPresent(AccountDisplayOrder.self, forKey: .displayOrder)
        // Keep saved entries recoverable; validate only when opening a connection.
    }
}
