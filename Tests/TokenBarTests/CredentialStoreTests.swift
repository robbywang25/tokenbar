import XCTest
import Security
@testable import TokenBar

final class CredentialStoreTests: XCTestCase {
    func testReadFailuresStillNeedAuthRegardlessOfReturnedData() {
        let oversized = Data(repeating: 0, count: ProviderClient.maximumBytes + 1) as NSData
        let results: [CFTypeRef?] = [nil, oversized]
        for status in [errSecItemNotFound, errSecAuthFailed, errSecInteractionNotAllowed] {
            for result in results {
                XCTAssertThrowsError(try CredentialStore.validatedRead(status: status, result: result)) { error in
                    XCTAssertEqual(error as? ProviderError, .needsAuth)
                }
            }
        }
    }

    func testSuccessfulReadWithoutDataStillNeedsAuth() {
        let results: [CFTypeRef?] = [nil, "synthetic-non-data" as NSString]
        for result in results {
            XCTAssertThrowsError(try CredentialStore.validatedRead(status: errSecSuccess, result: result)) { error in
                XCTAssertEqual(error as? ProviderError, .needsAuth)
            }
        }
    }

    func testDataAtOrBelowMaximumBytesIsReturnedUnchanged() throws {
        for count in [0, ProviderClient.maximumBytes - 1, ProviderClient.maximumBytes] {
            let data = Data(repeating: 42, count: count)
            XCTAssertEqual(try CredentialStore.validatedRead(status: errSecSuccess, result: data as NSData), data)
        }
    }

    func testDataAboveMaximumBytesIsInvalidRatherThanNeedingAuth() {
        let data = Data(repeating: 42, count: ProviderClient.maximumBytes + 1)
        XCTAssertThrowsError(try CredentialStore.validatedRead(status: errSecSuccess, result: data as NSData)) { error in
            XCTAssertEqual(error as? ProviderError, .invalidData)
            XCTAssertEqual((error as? ProviderError)?.readingStatus, .unavailable)
            XCTAssertEqual((error as? ProviderError)?.message, ProviderError.invalidData.message)
        }
    }
}
