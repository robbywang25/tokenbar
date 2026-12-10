import Darwin
import XCTest
@testable import TokenBar

final class LocalPersistenceFileOperationsTests: XCTestCase {
    func testFullSyncSucceedsWithoutFsyncFallback() throws {
        var calls: [String] = []
        let operations = LocalPersistenceFileOperations(fullSynchronize: { descriptor in
            XCTAssertEqual(descriptor, 42)
            calls.append("full")
            return 0
        }, synchronizeDescriptor: { _ in
            calls.append("fsync")
            return 0
        })
        try operations.synchronize(42)
        XCTAssertEqual(calls, ["full"])
    }

    func testFullSyncRetriesInterruptedCallsWithoutFallback() throws {
        var calls: [String] = []
        let operations = LocalPersistenceFileOperations(fullSynchronize: { _ in
            calls.append("full")
            if calls.count <= 2 { errno = EINTR; return -1 }
            return 0
        }, synchronizeDescriptor: { _ in
            calls.append("fsync")
            return 0
        })
        try operations.synchronize(42)
        XCTAssertEqual(calls, ["full", "full", "full"])
    }

    func testUnsupportedFullSyncFallsBackAndRetriesInterruptedFsync() throws {
        for unsupported in [ENOTSUP, EINVAL, ENOTTY] {
            var calls: [String] = []
            var fullAttempts = 0
            var syncAttempts = 0
            let operations = LocalPersistenceFileOperations(fullSynchronize: { descriptor in
                XCTAssertEqual(descriptor, 42)
                calls.append("full")
                fullAttempts += 1
                errno = fullAttempts == 1 ? EINTR : unsupported
                return -1
            }, synchronizeDescriptor: { descriptor in
                XCTAssertEqual(descriptor, 42)
                calls.append("fsync")
                syncAttempts += 1
                if syncAttempts <= 2 { errno = EINTR; return -1 }
                return 0
            })
            try operations.synchronize(42)
            XCTAssertEqual(calls, ["full", "full", "fsync", "fsync", "fsync"], "errno: \(unsupported)")
        }
    }

    func testFullSyncIOAndDescriptorErrorsDoNotFallBack() {
        for failure in [EIO, EBADF, ENOSPC, EACCES] {
            var calls: [String] = []
            let operations = LocalPersistenceFileOperations(fullSynchronize: { _ in
                calls.append("full")
                errno = failure
                return -1
            }, synchronizeDescriptor: { _ in
                calls.append("fsync")
                return 0
            })
            XCTAssertThrowsError(try operations.synchronize(42)) { error in
                guard case PersistenceError.unavailable = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertEqual(calls, ["full"], "errno: \(failure)")
        }
    }

    func testFallbackFsyncFailureIsPropagated() {
        var calls: [String] = []
        let operations = LocalPersistenceFileOperations(fullSynchronize: { _ in
            calls.append("full")
            errno = ENOTSUP
            return -1
        }, synchronizeDescriptor: { _ in
            calls.append("fsync")
            errno = EIO
            return -1
        })
        XCTAssertThrowsError(try operations.synchronize(42)) { error in
            guard case PersistenceError.unavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(calls, ["full", "fsync"])
    }
}
