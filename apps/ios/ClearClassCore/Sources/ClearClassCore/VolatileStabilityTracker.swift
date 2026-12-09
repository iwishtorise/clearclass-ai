import Foundation

/// Releases only the contiguous prefix that has remained unchanged for the
/// configured stability window. Once a token position is released it never
/// moves backwards, so later revisions cannot replay earlier speech.
public struct VolatileStabilityTracker: Sendable {
    private var tokens: [String] = []
    private var stableSince: [UInt64] = []
    private var emittedCount = 0
    private var emittedTokens: [String] = []
    private var firstObservedAt: UInt64?
    private var observationCount = 0

    public init() {}

    public mutating func observe(_ text: String, at timestamp: UInt64) {
        let incoming = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if firstObservedAt == nil, !incoming.isEmpty { firstObservedAt = timestamp }
        observationCount += 1
        var nextSince: [UInt64] = []
        nextSince.reserveCapacity(incoming.count)

        for index in incoming.indices {
            if index < tokens.count, index < stableSince.count, tokens[index] == incoming[index] {
                nextSince.append(stableSince[index])
            } else {
                nextSince.append(timestamp)
            }
        }

        tokens = incoming
        stableSince = nextSince
    }

    /// Returns the cumulative stable prefix when it advances. Consumers can
    /// use their own immutable cursor to extract only the new suffix.
    public mutating func stableText(at timestamp: UInt64, thresholdMilliseconds: UInt64) -> String? {
        var stablePrefixCount = 0
        guard observationCount >= 2 else { return nil }
        for since in stableSince {
            guard timestamp >= since, timestamp - since >= thresholdMilliseconds else { break }
            stablePrefixCount += 1
        }
        guard tokens.count >= emittedTokens.count,
              Array(tokens.prefix(emittedTokens.count)) == emittedTokens else { return nil }
        // Only the prefix that survived the previous hypothesis is safe. Never
        // release the newest volatile suffix merely because a deadline fired:
        // that suffix may be rewritten by the next SpeechTranscriber result.
        let releaseCount = stablePrefixCount
        guard releaseCount > emittedCount else { return nil }
        emittedCount = releaseCount
        emittedTokens = Array(tokens.prefix(releaseCount))
        return tokens.prefix(releaseCount).joined(separator: " ")
    }

    public mutating func reset() {
        tokens.removeAll(keepingCapacity: true)
        stableSince.removeAll(keepingCapacity: true)
        emittedCount = 0
        emittedTokens.removeAll(keepingCapacity: true)
        firstObservedAt = nil
        observationCount = 0
    }
}
