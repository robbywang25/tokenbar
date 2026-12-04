import Foundation

protocol QuotaProvider {
    static var kind: ProviderKind { get }
    func fetch(_ account: AccountConfig, range: QuotaHistoryRange) async throws -> AccountReading
}
