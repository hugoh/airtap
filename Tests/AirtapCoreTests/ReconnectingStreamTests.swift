import XCTest
@testable import AirtapCore

private final class FakeSession: StreamingSession {
    var connectError: Error?
    var blocksConnectUntilStopped = false
    /// Holds `setVolume` until `releaseVolume`, like a speaker that is slow to answer.
    var blocksVolume = false
    private let volumeGate = DispatchSemaphore(value: 0)
    private let unblocked = DispatchSemaphore(value: 0)
    private(set) var isConnecting = false
    private(set) var isStreaming = false
    private(set) var stopCount = 0
    private var receivedVolumes: [Double] = []
    let initialVolume: Double
    private var onFailure: ((Error) -> Void)?
    private let lock = NSLock()

    init(volume: Double = 30) { initialVolume = volume }

    func setVolume(percent: Double) {
        lock.lock()
        receivedVolumes.append(percent)
        lock.unlock()
        if blocksVolume { volumeGate.wait() }
    }

    var volumes: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return receivedVolumes
    }

    func releaseVolume() {
        blocksVolume = false
        volumeGate.signal()
    }

    func connect() throws {
        if blocksConnectUntilStopped {
            lock.lock()
            isConnecting = true
            lock.unlock()
            unblocked.wait()
            throw AirPlayError(description: "connection closed")
        }
        if let connectError { throw connectError }
    }

    func startStreaming(source: PCMSource, onFailure: @escaping (Error) -> Void) throws {
        lock.lock()
        self.onFailure = onFailure
        isStreaming = true
        lock.unlock()
    }

    func stop() {
        lock.lock()
        stopCount += 1
        isStreaming = false
        lock.unlock()
        unblocked.signal()
    }

    func failStream() {
        lock.lock()
        let callback = onFailure
        lock.unlock()
        callback?(AirPlayError(description: "boom"))
    }
}

private final class Silence: PCMSource {
    func readPacket(frames: Int) -> Data { Data(repeating: 0, count: frames * 4) }
}

final class ReconnectingStreamTests: XCTestCase {
    private var sessions: [FakeSession] = []
    private let lock = NSLock()
    private var nextConnectErrors: [Error?] = []
    private var blockNextConnect = false

    private func makeStream(retryDelay: TimeInterval = 0.02, stableAfter: TimeInterval = 30) -> ReconnectingStream {
        ReconnectingStream(
            source: Silence(), volume: 30, retryDelay: retryDelay, stableAfter: stableAfter,
            resolve: { _ in Speaker(name: "Test", host: "127.0.0.1", port: 1) },
            makeSession: { [self] _, volume in
                lock.lock()
                defer { lock.unlock() }
                let session = FakeSession(volume: volume)
                if !nextConnectErrors.isEmpty { session.connectError = nextConnectErrors.removeFirst() }
                session.blocksConnectUntilStopped = blockNextConnect
                sessions.append(session)
                return session
            }
        )
    }

    private var sessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count
    }

    private func session(_ index: Int) -> FakeSession {
        lock.lock()
        defer { lock.unlock() }
        return sessions[index]
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(condition(), what)
    }

    func testStreamFailureStartsANewSession() {
        let stream = makeStream()
        stream.start()
        waitUntil("first session streams") { sessionCount == 1 && session(0).isStreaming }

        session(0).failStream()

        waitUntil("second session streams") { sessionCount == 2 && session(1).isStreaming }
        XCTAssertEqual(session(0).stopCount, 1)
        stream.stop()
    }

    func testSimultaneousRestartRequestsCauseOneReconnect() {
        let stream = makeStream()
        stream.start()
        waitUntil("first session streams") { sessionCount == 1 && session(0).isStreaming }

        stream.restart(reason: "system woke")
        session(0).failStream()
        stream.restart(reason: "again")

        waitUntil("second session streams") { sessionCount == 2 && session(1).isStreaming }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(sessionCount, 2, "leftover requests must not trigger another reconnect")
        XCTAssertTrue(session(1).isStreaming)
        stream.stop()
    }

    func testConnectFailureIsRetriedAndTheFailedSessionIsStopped() {
        nextConnectErrors = [AirPlayError(description: "refused"), AirPlayError(description: "refused"), nil]
        let stream = makeStream()
        var states: [ReconnectingStream.State] = []
        let stateLock = NSLock()
        stream.onState = { state in
            stateLock.lock()
            states.append(state)
            stateLock.unlock()
        }
        stream.start()

        waitUntil("third attempt streams") { sessionCount == 3 && session(2).isStreaming }
        XCTAssertEqual(session(0).stopCount, 1)
        XCTAssertEqual(session(1).stopCount, 1)
        stateLock.lock()
        XCTAssertTrue(states.contains(.reconnecting("refused")))
        XCTAssertEqual(states.last, .streaming("Test"))
        stateLock.unlock()
        stream.stop()
    }

    func testVolumeChangesReachTheLiveSessionAndTheNextOne() {
        let stream = makeStream()
        stream.start()
        waitUntil("first session streams") { sessionCount == 1 && session(0).isStreaming }

        stream.setVolume(55)
        waitUntil("the live session gets the change") { session(0).volumes == [55] }

        session(0).failStream()
        waitUntil("second session streams") { sessionCount == 2 && session(1).isStreaming }
        XCTAssertEqual(session(1).initialVolume, 55, "a reconnect must not jump back to the starting volume")
        stream.stop()
    }

    func testAVolumeChangeWhileConnectingReachesTheSession() {
        blockNextConnect = true
        let stream = makeStream()
        stream.start()
        waitUntil("connect is in progress") { sessionCount == 1 && session(0).isConnecting }

        stream.setVolume(55)

        waitUntil("the connecting session gets the change") { session(0).volumes == [55] }
        stream.stop()
    }

    func testAVolumeChangeBeforeTheSessionIsReachableIsNotLost() {
        var stream: ReconnectingStream?
        let made = FakeSession()
        let created = ReconnectingStream(
            source: Silence(), volume: 30, retryDelay: 0.02,
            resolve: { _ in Speaker(name: "Test", host: "127.0.0.1", port: 1) },
            makeSession: { _, _ in
                stream?.setVolume(55)
                Thread.sleep(forTimeInterval: 0.1)  // the update runs now, while there is no session to tell
                return made
            }
        )
        stream = created
        created.start()
        waitUntil("the session gets the change") { made.volumes == [55] }
        created.stop()
        stream = nil
    }

    func testVolumeChangesDoNotBlockTheCallerAndAreCombined() {
        let stream = makeStream()
        stream.start()
        waitUntil("first session streams") { sessionCount == 1 && session(0).isStreaming }
        session(0).blocksVolume = true
        stream.setVolume(40)
        waitUntil("the speaker is working on the first change") { session(0).volumes == [40] }

        let started = Date()
        for percent in 41...80 { stream.setVolume(Double(percent)) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)

        session(0).releaseVolume()
        waitUntil("only the latest change follows") { session(0).volumes == [40, 80] }
        stream.stop()
    }

    /// Lets each session stream for a moment before it fails, and returns the gaps between one failure and the next session.
    private func gapsBetweenSessions(_ count: Int, stableAfter: TimeInterval) -> [TimeInterval] {
        let stream = makeStream(retryDelay: 0.1, stableAfter: stableAfter)
        stream.start()
        var gaps: [TimeInterval] = []
        for index in 0..<count {
            waitUntil("session \(index) streams") { sessionCount == index + 1 && session(index).isStreaming }
            Thread.sleep(forTimeInterval: 0.02)
            let failed = Date()
            session(index).failStream()
            waitUntil("session \(index + 1) starts") { sessionCount == index + 2 }
            gaps.append(Date().timeIntervalSince(failed))
        }
        stream.stop()
        return gaps
    }

    func testSessionsThatKeepEndingEarlyAreRetriedLessAndLessOften() {
        let gaps = gapsBetweenSessions(3, stableAfter: 30)
        XCTAssertGreaterThanOrEqual(gaps[0], 0.09)
        XCTAssertGreaterThanOrEqual(gaps[1], 0.19)
        XCTAssertGreaterThanOrEqual(gaps[2], 0.39)
    }

    func testAStableSessionResetsTheBackoff() {
        let started = Date()
        _ = gapsBetweenSessions(5, stableAfter: 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "growing delays would add up to 3.1 s")
    }

    func testWakingTheMacEndsALongRetryWait() {
        nextConnectErrors = [AirPlayError(description: "refused")]
        let stream = makeStream(retryDelay: 60)
        stream.start()
        waitUntil("the first attempt failed and the stream is waiting") { sessionCount == 1 && session(0).stopCount == 1 }

        stream.restart(reason: "system woke from sleep")

        waitUntil("the second attempt streams without waiting a minute") { sessionCount == 2 && session(1).isStreaming }
        stream.stop()
    }

    func testStopEndsTheSessionAndTheSupervisor() {
        let stream = makeStream()
        stream.start()
        waitUntil("first session streams") { sessionCount == 1 && session(0).isStreaming }

        stream.stop()

        XCTAssertFalse(session(0).isStreaming)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(sessionCount, 1, "nothing reconnects after stop")
    }

    func testStopInterruptsAConnectInProgressAndNothingStreams() {
        blockNextConnect = true
        let stream = makeStream()
        stream.start()
        waitUntil("connect is in progress") { sessionCount == 1 && session(0).isConnecting }

        let started = Date()
        stream.stop()

        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "stop must not wait for the connect to time out")
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(session(0).isStreaming)
        XCTAssertEqual(sessionCount, 1)
    }

    func testStopCancelsASlowSpeakerLookup() {
        let lookupStarted = DispatchSemaphore(value: 0)
        let stream = ReconnectingStream(
            source: Silence(), volume: 30, retryDelay: 0.02,
            resolve: { isCancelled in
                lookupStarted.signal()
                while !isCancelled() { Thread.sleep(forTimeInterval: 0.005) }
                throw AirPlayError(description: "lookup cancelled")
            },
            makeSession: { _, _ in FakeSession() }
        )
        stream.start()
        lookupStarted.wait()

        let started = Date()
        stream.stop()
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }
}
