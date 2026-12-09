import Foundation

public struct SpeechChunk: Equatable, Sendable {
    public let text: String
    public let wordCount: Int
    public let createdAt: Date
    public let reason: String
}

/// Converts the monotonic suffixes produced by IncrementalTranscript into
/// utterance-sized chunks. It never receives a cumulative prefix.
public struct SpeechChunkAggregator {
    public var minimumWords = 5
    public var maximumWords = 10
    public var pauseGrace: TimeInterval = 0.45
    public var maxTailAge: TimeInterval = 1.9
    private var words: [String] = []
    private var firstWordAt: Date?

    public init(
        minimumWords: Int = 5,
        maximumWords: Int = 10,
        pauseGrace: TimeInterval = 0.45,
        maxTailAge: TimeInterval = 1.9
    ) {
        self.minimumWords = minimumWords
        self.maximumWords = maximumWords
        self.pauseGrace = pauseGrace
        self.maxTailAge = maxTailAge
    }

    public var pendingWordCount: Int { words.count }
    public var pendingText: String { words.joined(separator: " ") }
    public var pendingAgeStart: Date? { firstWordAt }

    public mutating func append(_ suffix: String, now: Date = Date()) -> [SpeechChunk] {
        let incoming = suffix.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !incoming.isEmpty else { return [] }
        var chunks: [SpeechChunk] = []
        for word in incoming {
            if firstWordAt == nil { firstWordAt = now }
            words.append(word)
            if word.last.map({ ".!?".contains($0) }) == true {
                if let chunk = flush(reason: "punctuation", now: now) { chunks.append(chunk) }
            } else if words.count >= maximumWords {
                if let chunk = flush(reason: "size", now: now) { chunks.append(chunk) }
            }
        }
        return chunks
    }

    public mutating func flushIfDue(now: Date = Date()) -> [SpeechChunk] {
        guard let firstWordAt, !words.isEmpty else { return [] }
        let expired = now >= firstWordAt.addingTimeInterval(maxTailAge)
        guard expired || (now >= firstWordAt.addingTimeInterval(pauseGrace) && words.count >= minimumWords) else { return [] }
        return [flush(reason: expired ? "max_tail_age" : "pause", now: now)!]
    }

    public mutating func flush(reason: String = "final", now: Date = Date()) -> SpeechChunk? {
        guard !words.isEmpty else { return nil }
        let chunk = SpeechChunk(text: words.joined(separator: " "), wordCount: words.count, createdAt: firstWordAt ?? now, reason: reason)
        words.removeAll(keepingCapacity: true)
        firstWordAt = nil
        return chunk
    }
}
