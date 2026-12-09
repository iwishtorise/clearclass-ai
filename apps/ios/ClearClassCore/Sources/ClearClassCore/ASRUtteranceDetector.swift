import Foundation

public struct ASRUtteranceDetector {
    public enum Transition: Equatable { case same(UUID), new(UUID, String) }
    public private(set) var utteranceID: UUID?
    private var previous: [String] = []
    private var previousAt: UInt64?
    public init() {}

    public mutating func observe(_ text: String, at timestamp: UInt64 = PipelineDiagnosticsRecorder.now()) -> Transition {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return .same(utteranceID ?? UUID()) }
        guard let current = utteranceID else { let id = UUID(); utteranceID = id; previous = words; previousAt = timestamp; return .new(id, "first_utterance") }
        let commonPrefix = zip(previous, words).prefix { $0.0 == $0.1 }.count
        let suffixOverlap = longestSuffixPrefixOverlap(previous, words)
        let isPrefixRevision = words.count <= previous.count && Array(previous.prefix(words.count)) == words
        if commonPrefix > 0 || isPrefixRevision { previous = words; return .same(current) }
        // A new result that begins with the tail of the previous result is a
        // strong segment boundary. No short revision is split automatically:
        // it must either have a suffix overlap or no shared textual frontier.
        let elapsed = previousAt.map { timestamp >= $0 ? timestamp - $0 : 0 } ?? 0
        let temporalBoundary = previous.count == 1 && words.count >= 1 && elapsed >= 400
        if suffixOverlap >= 2 || (commonPrefix == 0 && previous.count >= 2 && words.count >= 2) || temporalBoundary {
            let id = UUID(); utteranceID = id; previous = words; previousAt = timestamp
            return .new(id, suffixOverlap >= 2 ? "suffix_overlap" : (temporalBoundary ? "temporal_gap" : "disconnected_text"))
        }
        previous = words; previousAt = timestamp
        return .same(current)
    }

    private func longestSuffixPrefixOverlap(_ a: [String], _ b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let maxCount = min(a.count, b.count)
        return (1...maxCount).reversed().first { Array(a.suffix($0)) == Array(b.prefix($0)) } ?? 0
    }
}
