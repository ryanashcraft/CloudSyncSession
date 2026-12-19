import Foundation
@testable import SyncSessionCore
import XCTest

/// The streams under many threads at once. Each thread both changes the session and makes
/// streams, so the two keep interleaving. Each test ends by releasing the session, which ends
/// every stream, so a reader has seen all it ever will once its loop finishes.
final class SessionStreamsStressTests: XCTestCase {
    func testEveryEventsReaderGetsEveryChangeOnceAndInTheSameOrder() async {
        var test: TestSession? = TestSession()
        let readers = (0 ..< 4).map { _ in test!.session.events }
        let announcedBefore = test!.session.announcedEventCount

        let reading = readers.map { events in
            Task {
                var seen: [String] = []

                for await event in events {
                    seen.append(String(describing: event))
                }

                return seen
            }
        }

        test!.startRunning()

        await onThreads(4) { [session = test!.session] thread in
            for round in 0 ..< 100 {
                switch round % 6 {
                case 0:
                    session.fetch(FetchOperation(changeToken: thread * 1000 + round))
                case 1, 2:
                    session.modify(makeModify())
                case 3:
                    session.accountStatusChanged(thread.isMultiple(of: 2) ? .available : .unavailable)
                case 4:
                    session.stop()
                default:
                    if round.isMultiple(of: 5) {
                        session.reset()
                    }

                    session.start()
                }

                // Make a stream and drop it at once.
                switch (round + thread) % 6 {
                case 0:
                    _ = session.events
                case 1:
                    _ = session.states
                case 2:
                    _ = session.halts
                case 3:
                    _ = session.accountStatuses
                case 4:
                    _ = session.fetchCompletions
                default:
                    _ = session.modifyCompletions
                }
            }
        }

        // Let the operation under way, if any, report before counting what was announced.
        await test!.session.stopAndWait()

        let announced = test!.session.announcedEventCount - announcedBefore

        test = nil

        var sequences: [[String]] = []

        for reader in reading {
            await sequences.append(reader.value)
        }

        XCTAssertGreaterThanOrEqual(announced, 400)

        for (index, sequence) in sequences.enumerated() {
            XCTAssertEqual(sequence.count, announced, "Reader \(index) got \(sequence.count) of the \(announced) events announced")
        }

        for (index, sequence) in sequences.enumerated().dropFirst() {
            XCTAssertTrue(sequence == sequences[0], "Reader \(index) got the events in a different order from reader 0")
        }
    }

    func testAccountStatusesAndHaltsMadeDuringChangesEndOnTheFinalValue() async {
        var test: TestSession? = TestSession()

        // Made before any change, with nothing to race, so they record every value in order.
        let allStatuses = test!.session.accountStatuses
        let allHalts = test!.session.halts

        let statuses = Collected<AsyncStream<TestBackend.AccountStatus?>>()
        let halts = Collected<AsyncStream<Error?>>()

        await onThreads(4) { [session = test!.session] thread in
            for round in 0 ..< 100 {
                switch (round + thread) % 4 {
                case 0:
                    session.accountStatusChanged(.available)
                case 1:
                    session.stop()
                case 2:
                    session.start()
                default:
                    if round.isMultiple(of: 5) {
                        session.reset()
                    } else {
                        session.accountStatusChanged(.unavailable)
                    }
                }

                statuses.append(session.accountStatuses)
                halts.append(session.halts)
            }
        }

        // A stream made now, with nothing changing, starts on the session's final value.
        var finalStatus = test!.session.accountStatuses.makeAsyncIterator()
        var finalHalt = test!.session.halts.makeAsyncIterator()
        let status = await finalStatus.next()
        let isHalted = await finalHalt.next().map { $0 is TestBackend.StopError }

        test = nil

        var statusHistory: [TestBackend.AccountStatus?] = []
        var haltHistory: [Bool] = []

        for await status in allStatuses {
            statusHistory.append(status)
        }

        for await halt in allHalts {
            haltHistory.append(halt is TestBackend.StopError)
        }

        XCTAssertEqual(statusHistory.last, status)
        XCTAssertEqual(haltHistory.last, isHalted)

        // A stream starts on the value current when it was made and then follows every change, so
        // what it sends is the end of the history, and its last element is the final value.
        for stream in statuses.values {
            var sent: [TestBackend.AccountStatus?] = []

            for await status in stream {
                sent.append(status)
            }

            XCTAssertEqual(sent.last, status, "An accountStatuses stream did not end on the final status")
            XCTAssertEqual(sent, Array(statusHistory.suffix(sent.count)), "An accountStatuses stream sent a status out of order")
        }

        for stream in halts.values {
            var sent: [Bool] = []

            for await halt in stream {
                sent.append(halt is TestBackend.StopError)
            }

            XCTAssertEqual(sent.last, isHalted, "A halts stream did not end on the final halt")
            XCTAssertEqual(sent, Array(haltHistory.suffix(sent.count)), "A halts stream sent a halt out of order")
        }
    }
}

/// Runs `body` on `count` threads of its own, all let go at once, and returns when every one has
/// finished.
private func onThreads(_ count: Int, _ body: @escaping @Sendable (Int) -> Void) async {
    let startLine = StartLine(count: count)
    let group = DispatchGroup()

    for index in 0 ..< count {
        group.enter()

        Thread {
            startLine.arriveAndWait()
            body(index)
            group.leave()
        }.start()
    }

    await withCheckedContinuation { continuation in
        group.notify(queue: .global()) {
            continuation.resume()
        }
    }
}

/// Holds threads until all of them have arrived.
private final class StartLine: @unchecked Sendable {
    private let condition = NSCondition()
    private var waiting: Int

    init(count: Int) {
        waiting = count
    }

    func arriveAndWait() {
        condition.lock()
        defer { condition.unlock() }

        waiting -= 1

        if waiting == 0 {
            condition.broadcast()
        }

        while waiting > 0 {
            condition.wait()
        }
    }
}

/// Values appended from several threads.
private final class Collected<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }

        return storage
    }

    func append(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }

        storage.append(value)
    }
}
