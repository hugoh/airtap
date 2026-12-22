import Foundation

/// Decides how often a failed tap rebuild is tried again. Attempts are counted per situation: once something the tap
/// depends on changes, the earlier failures say nothing about the next attempt, so counting starts over.
struct RebuildRetryPolicy<Situation: Equatable> {
    let maxRetries: Int
    private(set) var retries = 0
    private var failedSituation: Situation?

    init(maxRetries: Int = 5) { self.maxRetries = maxRetries }

    /// How long to wait before the next attempt, or nil to give up until the situation changes.
    mutating func delay(afterFailureIn situation: Situation) -> TimeInterval? {
        if situation != failedSituation {
            failedSituation = situation
            retries = 0
        }
        guard retries < maxRetries else { return nil }
        retries += 1
        return TimeInterval(retries)
    }

    mutating func succeeded() {
        failedSituation = nil
        retries = 0
    }
}
