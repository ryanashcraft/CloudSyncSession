import CloudKit
@testable import CloudSyncSession
@testable import SyncSessionCore
import XCTest

private let concurrencyTestZoneID = CKRecordZone.ID(
    zoneName: "ConcurrencyTests",
    ownerName: CKCurrentUserDefaultName
)

final class SessionStateConcurrencyTests: XCTestCase {
    private func makeSession() -> CloudSyncSession {
        CloudSyncSession(
            operationHandler: ScriptedOperationHandler(),
            zoneID: concurrencyTestZoneID,
            resolveConflict: { _, _ in nil },
            resolveExpiredChangeToken: { nil }
        )
    }

    /// Readers on other queues must tolerate a subscriber arriving concurrently.
    func testConcurrentReadsWhileSubscribing() {
        let session = makeSession()
        let readerQueue = DispatchQueue(label: "reader", attributes: .concurrent)
        let reads = expectation(description: "reads")
        reads.expectedFulfillmentCount = 64

        for _ in 0 ..< 64 {
            readerQueue.async {
                _ = session.state.isRunning
                reads.fulfill()
            }
        }

        let states = session.states

        session.accountStatusChanged(.available)

        withExtendedLifetime(states) {
            wait(for: [reads], timeout: 5)
        }
    }
}
