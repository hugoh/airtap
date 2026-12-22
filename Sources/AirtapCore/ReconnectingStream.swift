import Foundation

/// What the supervisor needs from a streaming session; `AirPlaySender` in production, a fake in tests.
/// `stop` must be safe to call from another thread while `connect` is still blocked.
protocol StreamingSession: AnyObject {
    func connect() throws
    func startStreaming(source: PCMSource, onFailure: @escaping (Error) -> Void) throws
    func stop()
    func setVolume(percent: Double)
    var senderStats: SenderStats? { get }
}

extension StreamingSession {
    var senderStats: SenderStats? { nil }
}

extension AirPlaySender: StreamingSession {
    var senderStats: SenderStats? { diagnostics }
}

/// Keeps one PCM source streaming to one speaker, reconnecting with backoff whenever the session fails.
public final class ReconnectingStream {
    public enum State: Equatable {
        case connecting
        case streaming(String)
        case reconnecting(String)
    }

    /// Where the stream stands, for display.
    public struct Connection: Equatable {
        public var speaker: Speaker?
        public var connectedSince: Date?
        public var reconnects = 0
        public var lastReconnectReason: String?
        public var sender: SenderStats?
    }

    /// Finds the speaker. It may take seconds, so it is handed a check for "stop was requested, give up".
    public typealias Resolve = (_ isCancelled: () -> Bool) throws -> Speaker

    private let source: PCMSource
    private let retryDelay: TimeInterval
    /// A stream that lasted this long counts as having worked; a shorter one keeps the backoff growing.
    private let stableAfter: TimeInterval
    private let resolve: Resolve
    private let makeSession: (Speaker, Double) -> StreamingSession
    private var volume: Double

    private let condition = NSCondition()
    private var stopped = false
    private var finished = false
    private var restartReason: String?
    private var retryNow = false
    private var volumeUpdatePending = false
    private let volumeQueue = DispatchQueue(label: "airtap.volume", qos: .userInitiated)
    private var current: StreamingSession?
    private var stateHandler: ((State) -> Void)?
    private var speaker: Speaker?
    private var connectedSince: Date?
    private var reconnects = 0
    private var lastReconnectReason: String?

    public var connection: Connection {
        locked {
            Connection(
                speaker: speaker, connectedSince: connectedSince, reconnects: reconnects,
                lastReconnectReason: lastReconnectReason, sender: connectedSince == nil ? nil : current?.senderStats
            )
        }
    }

    public var onState: ((State) -> Void)? {
        get { locked { stateHandler } }
        set { locked { stateHandler = newValue } }
    }

    public convenience init(source: PCMSource, volume: Double, resolve: @escaping Resolve) {
        self.init(source: source, volume: volume, retryDelay: 1, resolve: resolve) {
            AirPlaySender(host: $0.host, port: $0.port, volumePercent: $1)
        }
    }

    init(
        source: PCMSource, volume: Double, retryDelay: TimeInterval, stableAfter: TimeInterval = 30,
        resolve: @escaping Resolve, makeSession: @escaping (Speaker, Double) -> StreamingSession
    ) {
        self.source = source
        self.volume = volume
        self.retryDelay = retryDelay
        self.stableAfter = stableAfter
        self.resolve = resolve
        self.makeSession = makeSession
    }

    private func locked<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    public func start() {
        Thread.detachNewThread { [self] in supervise() }
    }

    /// Returns once the supervisor has let go of the speaker. A connect in progress is interrupted rather than awaited.
    public func stop() {
        condition.lock()
        stopped = true
        let session = current
        condition.broadcast()
        condition.unlock()

        session?.stop()

        condition.lock()
        let deadline = Date().addingTimeInterval(8)
        while !finished, condition.wait(until: deadline) {}
        condition.unlock()
    }

    /// Applies to the current session, even one still connecting, and to every session that replaces it. Returns at once:
    /// telling the speaker can take seconds, and changes made meanwhile are combined into one update with the latest value.
    public func setVolume(_ percent: Double) {
        let isScheduled = locked { () -> Bool in
            volume = percent
            defer { volumeUpdatePending = true }
            return volumeUpdatePending
        }
        if !isScheduled { sendLatestVolume() }
    }

    /// Always from the one queue, so an older value never overtakes a newer one.
    private func sendLatestVolume() {
        volumeQueue.async { [self] in
            let (session, latest) = locked { () -> (StreamingSession?, Double) in
                volumeUpdatePending = false
                return (current, volume)
            }
            session?.setVolume(percent: latest)
        }
    }

    /// Drops the current session and connects again, e.g. after the Mac wakes from sleep. If the stream is waiting to
    /// retry, it does so now. Requests that arrive before the reconnect happens are satisfied by that one reconnect.
    public func restart(reason: String) {
        requestRestart(reason: reason, retryNow: true)
    }

    private func requestRestart(reason: String, retryNow: Bool) {
        condition.lock()
        if restartReason == nil { restartReason = reason }
        if retryNow { self.retryNow = true }
        condition.broadcast()
        condition.unlock()
    }

    /// Doubles up to sixty times the base delay, so a speaker left off overnight is not searched for all night.
    static func nextBackoff(after current: TimeInterval, base: TimeInterval) -> TimeInterval {
        min(current * 2, base * 60)
    }

    private func supervise() {
        var backoff = retryDelay
        while !isStopped {
            publish(.connecting)
            locked {
                restartReason = nil
                retryNow = false
            }
            var session: StreamingSession?
            do {
                let speaker = try resolve { [self] in isStopped }
                let startingVolume = locked { volume }
                let candidate = makeSession(speaker, startingVolume)
                session = candidate
                guard adopt(candidate) else { break }
                // A change made before the session was adopted could not reach it.
                if locked({ volume }) != startingVolume { sendLatestVolume() }
                try candidate.connect()
                try candidate.startStreaming(source: source) { [self] error in
                    requestRestart(reason: "stream failed: \(error)", retryNow: false)
                }
                locked {
                    self.speaker = speaker
                    connectedSince = Date()
                }
                let started = Clock.now()
                publish(.streaming(speaker.name))
                let reason = waitForRestartRequest()
                locked { connectedSince = nil }
                release(candidate)
                guard let reason else { break }
                noteReconnect(reason)
                Log.info("session", "restarting: \(reason)")
                publish(.reconnecting(reason))
                // Another device may have taken the speaker; coming straight back every time would fight over it.
                if Clock.now() - started >= stableAfter { backoff = retryDelay }
                backoff = pause(beforeRetryAfter: backoff)
            } catch {
                if let session { release(session) }
                if isStopped { break }
                noteReconnect("\(error)")
                Log.info("session", "could not stream: \(error)")
                publish(.reconnecting("\(error)"))
                backoff = pause(beforeRetryAfter: backoff)
            }
        }
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    private var isStopped: Bool { locked { stopped } }

    private func noteReconnect(_ reason: String) {
        locked {
            reconnects += 1
            lastReconnectReason = reason.replacingOccurrences(of: "stream failed: ", with: "")
        }
    }

    /// Makes the session reachable by `stop`. Returns false if stop already happened, so it must not connect at all.
    private func adopt(_ session: StreamingSession) -> Bool {
        locked {
            guard !stopped else { return false }
            current = session
            return true
        }
    }

    private func release(_ session: StreamingSession) {
        locked { current = nil }
        session.stop()
    }

    /// Returns the reason to restart, or nil when the stream was stopped. The request is served by the restart itself, so
    /// only one that arrives later shortens the pause that follows.
    private func waitForRestartRequest() -> String? {
        condition.lock()
        defer { condition.unlock() }
        while restartReason == nil, !stopped { condition.wait() }
        retryNow = false
        return stopped ? nil : restartReason
    }

    /// Waits before the next attempt and returns the backoff for the one after it. `restart` ends the wait, and since
    /// something changed (the Mac woke up), the backoff starts over.
    private func pause(beforeRetryAfter backoff: TimeInterval) -> TimeInterval {
        let deadline = Date().addingTimeInterval(backoff)
        condition.lock()
        defer { condition.unlock() }
        while !stopped, !retryNow, condition.wait(until: deadline) {}
        return retryNow ? retryDelay : Self.nextBackoff(after: backoff, base: retryDelay)
    }

    private func publish(_ state: State) {
        Log.debug("state") { "\(state)" }
        onState?(state)
    }
}
