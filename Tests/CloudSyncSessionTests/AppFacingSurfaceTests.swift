import CloudKit
import CloudSyncSession
import XCTest

/// Uses the library the way an app does: through `import CloudSyncSession` alone, with no access
/// to anything internal. Most of what this file checks, it checks by compiling. If a name an app
/// depends on moves or changes shape, this file stops building.
final class AppFacingSurfaceTests: XCTestCase {
    func testSessionCanBeBuiltAndDrivenThroughItsPublicNames() async throws {
        let session = CloudSyncSession(
            operationHandler: SucceedingHandler(),
            zoneID: zoneID,
            accountStatusProvider: { .available },
            resolveConflict: { client, _ in client },
            resolveExpiredChangeToken: { nil }
        )
        let modifyCompletions = session.modifyCompletions
        var fetchCompletions = session.fetchCompletions.makeAsyncIterator()

        session.start()
        session.modify(ModifyOperation(records: [makeRecord()], recordIDsToDelete: [], checkpointID: checkpointID, userInfo: nil))
        session.fetch(FetchOperation(changeToken: nil))

        let modifyCompletion = await modifyCompletions.first { [checkpointID] completed, _ in completed.checkpointID == checkpointID }
        let saved = try XCTUnwrap(modifyCompletion).1

        XCTAssertEqual(saved.savedRecords.count, 1)
        XCTAssertEqual(saved.deletedRecordIDs.count, 0)

        let fetchCompletion = await fetchCompletions.next()
        let (fetchOperation, fetched) = try XCTUnwrap(fetchCompletion)

        _ = fetchOperation.id
        _ = (fetched.changeToken, fetched.changedRecords, fetched.deletedRecordIDs, fetched.hasMore)

        let state: SyncState = session.state

        XCTAssertTrue(state.isRunning)
        XCTAssertFalse(state.isStarting)
        XCTAssertFalse(state.isHalted)
        XCTAssertEqual(state.hasGoodAccountStatus, true)
        XCTAssertEqual(state.hasCreatedZone, true)
        XCTAssertEqual(state.hasCreatedSubscription, true)
        XCTAssertEqual(state.retryCount, 0)
        XCTAssertNil(state.lastRetryError)
        XCTAssertNil(state.lastHaltedDate)
        _ = (state.isFetching, state.isModifying, state.hasWorkQueued)

        session.stop()

        var halts = session.halts.makeAsyncIterator()
        let currentHalt = await halts.next()
        let halt = try XCTUnwrap(currentHalt ?? nil)

        XCTAssertTrue(halt is StopError)
        XCTAssertEqual((halt as? LocalizedError)?.errorDescription, "Stopped")

        session.reset()
    }

    func testEventsCanBeMatchedByTheCasesAnAppLooksFor() {
        let fetchFailure = SyncEvent.workFailure(.fetch(FetchOperation(changeToken: nil)), CKError(.networkUnavailable))
        let retry = SyncEvent.retry(.modify(makeModify()), CKError(.quotaExceeded), 315)
        let halt = SyncEvent.halt(CKError(.quotaExceeded))
        let queued = SyncEvent.doWork(.modify(makeModify()))

        XCTAssertNotNil(failedFetch(in: fetchFailure))
        XCTAssertNil(failedFetch(in: halt))
        XCTAssertEqual((storageError(in: retry) as? CKError)?.code, .quotaExceeded)
        XCTAssertEqual((storageError(in: halt) as? CKError)?.code, .quotaExceeded)
        XCTAssertNil(storageError(in: queued))

        if case let .doWork(.modify(operation)) = queued {
            XCTAssertNil(operation.checkpointID)
        } else {
            XCTFail("A queued modify should match .doWork(.modify)")
        }
    }

    /// Apps read the queued fetches and their change tokens by reflection, by these names.
    func testQueuedFetchesCanBeReadByReflection() {
        let session = CloudSyncSession(
            operationHandler: SucceedingHandler(),
            zoneID: zoneID,
            resolveConflict: { _, _ in nil },
            resolveExpiredChangeToken: { nil }
        )
        let operation = FetchOperation(changeToken: nil)

        session.fetch(operation)

        XCTAssertEqual(session.state.queuedFetches.map(\.id), [operation.id])
        XCTAssertTrue(operation.hasReflectedChangeToken)
    }

    func testAnAppCanConformTheSessionToItsOwnProtocols() {
        let session = CloudSyncSession(
            operationHandler: SucceedingHandler(),
            zoneID: zoneID,
            resolveConflict: { _, _ in nil },
            resolveExpiredChangeToken: { nil }
        )
        let registry = SessionRegistry()

        registry.register(session)
        XCTAssertTrue(registry.current === session)
    }

    func testAsyncSurfaceIsReachableThroughThePublicNames() async throws {
        let session = CloudSyncSession(
            operationHandler: SucceedingHandler(),
            zoneID: zoneID,
            accountStatusProvider: { .available },
            resolveConflict: { client, _ in client },
            resolveExpiredChangeToken: { nil }
        )

        var events: AsyncStream<SyncEvent>.Iterator = session.events.makeAsyncIterator()
        var modifyCompletions: AsyncStream<(ModifyOperation, ModifyOperation.Response)>.Iterator = session.modifyCompletions.makeAsyncIterator()
        var fetchCompletions: AsyncStream<(FetchOperation, FetchOperation.Response)>.Iterator = session.fetchCompletions.makeAsyncIterator()
        var halts: AsyncStream<Error?>.Iterator = session.halts.makeAsyncIterator()
        var accountStatuses: AsyncStream<CKAccountStatus?>.Iterator = session.accountStatuses.makeAsyncIterator()
        let states: AsyncStream<SyncState> = session.states

        guard case .some(nil) = await accountStatuses.next() else {
            return XCTFail("A session that has not looked up the account status reports nil first")
        }

        session.start()

        let accountStatus = await accountStatuses.next()

        XCTAssertEqual(accountStatus, .available)

        let saved: ModifyOperation.Response = try await session.perform(
            ModifyOperation(records: [makeRecord()], recordIDsToDelete: [], checkpointID: checkpointID, userInfo: nil)
        )
        let fetched: FetchOperation.Response = try await session.perform(FetchOperation(changeToken: nil))

        XCTAssertEqual(saved.savedRecords.count, 1)
        XCTAssertFalse(fetched.hasMore)

        let modifyCompletion = await modifyCompletions.next()
        let fetchCompletion = await fetchCompletions.next()

        XCTAssertEqual(modifyCompletion?.0.checkpointID, checkpointID)
        XCTAssertNotNil(fetchCompletion?.0.id)

        guard case .start = await events.next() else {
            return XCTFail("The first event should be the start")
        }

        guard case .some(nil) = await halts.next() else {
            return XCTFail("A session that is not halted reports nil first")
        }

        session.stop()

        let halt = await halts.next()

        XCTAssertTrue((halt ?? nil) is StopError)

        for await state in states where state.isHalted {
            break
        }

        do {
            _ = try await session.perform(FetchOperation(changeToken: nil))

            XCTFail("A stopped session should not take work")
        } catch SessionInterruption.stopped {
            // Expected.
        } catch SessionInterruption.halted {
            XCTFail("stop() is reported as stopped, not halted")
        } catch SessionInterruption.reset {
            XCTFail("stop() is reported as stopped, not reset")
        } catch is DuplicateFetchError {
            XCTFail("Nothing else was queued")
        }
    }

    // MARK: Helpers

    private let zoneID = CKRecordZone.ID(zoneName: "app-facing", ownerName: CKCurrentUserDefaultName)
    private let checkpointID = UUID()

    private func makeRecord() -> CKRecord {
        CKRecord(recordType: "Test", recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zoneID))
    }

    private func makeModify() -> ModifyOperation {
        ModifyOperation(records: [], recordIDsToDelete: [], checkpointID: nil, userInfo: nil)
    }

    private func failedFetch(in event: SyncEvent?) -> (FetchOperation, Error)? {
        if case let .workFailure(.fetch(operation), error) = event {
            return (operation, error)
        }

        return nil
    }

    private func storageError(in event: SyncEvent?) -> Error? {
        switch event {
        case let .retry(_, error, _), let .halt(error):
            return error
        default:
            return nil
        }
    }
}

// MARK: What an app adds to the library's types

private protocol Registrable: AnyObject {}

/// An app conforms the session to protocols of its own, such as a dependency key.
extension CloudSyncSession: Registrable {}

private final class SessionRegistry {
    private(set) var current: Registrable?

    func register(_ session: Registrable) {
        current = session
    }
}

extension StopError: LocalizedError {
    public var errorDescription: String? {
        "Stopped"
    }
}

private extension SyncState {
    var queuedFetches: [FetchOperation] {
        Mirror(reflecting: self).descendant("fetchQueue") as? [FetchOperation] ?? []
    }
}

private extension FetchOperation {
    var hasReflectedChangeToken: Bool {
        Mirror(reflecting: self).children.contains { $0.label == "changeToken" }
    }
}

private final class SucceedingHandler: OperationHandler {
    func handle(fetchOperation: FetchOperation) async throws -> FetchOperation.Response {
        FetchOperation.Response(changeToken: fetchOperation.changeToken, changedRecords: [], deletedRecordIDs: [], hasMore: false)
    }

    func handle(modifyOperation: ModifyOperation) async throws -> ModifyOperation.Response {
        ModifyOperation.Response(savedRecords: modifyOperation.records, deletedRecordIDs: modifyOperation.recordIDsToDelete)
    }

    func handle(createZoneOperation _: CreateZoneOperation) async throws -> Bool {
        true
    }

    func handle(createSubscriptionOperation _: CreateSubscriptionOperation) async throws -> Bool {
        true
    }
}
