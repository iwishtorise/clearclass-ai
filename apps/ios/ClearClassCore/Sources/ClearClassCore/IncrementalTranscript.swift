import Foundation

public struct RecognitionPassState {
    public private(set) var generation: UUID?
    public private(set) var cursor = IncrementalTranscript()
    private var latestVolatile = ""
    private var safeVolatilePrefix = ""
    private var immediateWordCount: Int?
    public init() {}

    public mutating func begin(_ id: UUID) -> String {
        guard generation != id else { return "" }
        let tail = settle()
        cursor.reset()
        generation = id
        return tail
    }

    public mutating func update(_ text: String, id: UUID) -> String {
        guard generation == id, !text.isEmpty else { return "" }
        return cursor.update(text)
    }

    public mutating func updateStable(_ text: String, id: UUID) -> String {
        guard generation == id, !text.isEmpty else { return "" }
        return cursor.updateStable(text)
    }

    public mutating func observeVolatile(_ text: String, id: UUID) {
        guard generation == id, !text.isEmpty else { return }
        latestVolatile = text
    }

    /// Cumulative volatile hypotheses own token positions within a pass.
    /// Revisions to positions already handed off cannot retract or replay them.
    public mutating func deliverVolatile(_ text: String, id: UUID) -> String {
        guard generation == id, !text.isEmpty else { return "" }
        latestVolatile = text
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let delivered = immediateWordCount ?? 0
        guard words.count > delivered else { return "" }

        // Keep the final word provisional: SpeechTranscriber commonly grows
        // it over several volatile hypotheses ("tem" -> "temáticas"). Only
        // words followed by another word are safe to hand to TTS.
        let lastWordIsFinished = words.last?.last.map { ".!?".contains($0) } ?? false
        let end = lastWordIsFinished ? words.count : max(delivered, words.count - 1)
        guard end > delivered else { return "" }
        immediateWordCount = end
        return words[delivered..<end].joined(separator: " ")
    }

    /// Releases the current provisional tail after a short recognition pause.
    /// This is deliberately independent of `isFinal`; it only releases text
    /// that was already observed in the latest volatile hypothesis.
    public mutating func flushProvisionalTail() -> String {
        guard generation != nil, let delivered = immediateWordCount else { return "" }
        let words = latestVolatile.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count > delivered else { return "" }
        immediateWordCount = words.count
        return words[delivered...].joined(separator: " ")
    }

    public mutating func observeStablePrefix(_ text: String, id: UUID) {
        guard generation == id, !text.isEmpty else { return }
        safeVolatilePrefix = text
    }

    public mutating func commitSafeVolatile() -> String {
        guard immediateWordCount == nil else { return "" }
        guard generation != nil else { return "" }
        guard !latestVolatile.isEmpty else { return cursor.commitSafeVolatile() }
        let prefix = safeVolatilePrefix
        let safeWords = prefix.split(whereSeparator: { $0.isWhitespace })
        let latestWords = latestVolatile.split(whereSeparator: { $0.isWhitespace })
        let common = zip(safeWords, latestWords).prefix { $0.0 == $0.1 }.count
        return cursor.updateStable(safeWords.prefix(common).joined(separator: " "))
    }

    public mutating func beginUtterance(_ id: UUID) -> String {
        guard generation == id else { return "" }
        let tail = settle()
        cursor.reset()
        return tail
    }

    public mutating func settle() -> String {
        defer {
            latestVolatile = ""
            safeVolatilePrefix = ""
            immediateWordCount = nil
        }
        if let delivered = immediateWordCount {
            return latestVolatile.split(whereSeparator: { $0.isWhitespace }).dropFirst(delivered).joined(separator: " ")
        }
        return latestVolatile.isEmpty ? cursor.flush() : cursor.update(latestVolatile, final: true)
    }

    public mutating func end(_ id: UUID, final: String) -> String {
        guard generation == id else { return "" }
        if immediateWordCount != nil {
            if !final.isEmpty { latestVolatile = final }
            let tail = settle()
            generation = nil
            cursor.reset()
            return tail
        }
        let tail = final.isEmpty ? settle() : cursor.update(final, final: true)
        latestVolatile = ""
        safeVolatilePrefix = ""
        generation = nil
        cursor.reset()
        return tail
    }
}

/// A cursor is scoped to a recognition session, never to the text itself.
/// Revisions behind the cursor cannot retract speech already delivered.
public struct IncrementalTranscript {
    private var previous: [String] = []
    private var committed = 0
    private var previouslyStablePrefix = 0
    private var deliveredTokens: [String] = []
    private var safePrefixCount = 0
    public private(set) var lastDiagnostic = ""
    public private(set) var rejectedText = ""
    public private(set) var rejectionReason = ""
    public var latestObservedText: String { previous.joined(separator: " ") }
    public var committedTokenCount: Int { committed }
    public var committedText: String { previous.prefix(committed).joined(separator: " ") }
    public var pendingUnstableText: String { previous.dropFirst(committed).joined(separator: " ") }
    public init() {}
    public mutating func updateStable(_ text: String) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return "" }

        if committed > 0 {
            let protectedCount = min(committed, previous.count)
            guard words.count >= protectedCount,
                  Array(words.prefix(protectedCount)) == Array(previous.prefix(protectedCount)) else {
                rejectedText = text
                rejectionReason = "stable_revision_behind_spoken_frontier"
                lastDiagnostic = "rawText=\(text.debugDescription) stableRevisionRejected=true committedWords=\(committed)"
                return ""
            }
        }

        previous = words
        previouslyStablePrefix = words.count
        safePrefixCount = words.count
        guard words.count > committed else { return "" }
        let freshWords = Array(words[committed...])
        committed = words.count
        deliveredTokens.append(contentsOf: freshWords)
        rejectedText = ""
        rejectionReason = ""
        lastDiagnostic = "rawText=\(text.debugDescription) stableCommit=true newStableWords=\(freshWords.joined(separator: " ").debugDescription) committedWords=\(committed)"
        return freshWords.joined(separator: " ")
    }

    public mutating func commitSafeVolatile() -> String {
        guard safePrefixCount > committed else { return "" }
        let suffix = previous[committed..<safePrefixCount]
        committed = safePrefixCount
        deliveredTokens.append(contentsOf: suffix)
        return suffix.joined(separator: " ")
    }

    public mutating func update(_ text: String, final: Bool = false) -> String {
        let previousText = previous.joined(separator: " ")
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        // Rebase only the un-delivered part when ASR revises text before the
        // frontier. The delivered frontier itself is immutable.
        if committed > 0 && (words.count < committed || Array(words.prefix(committed)) != Array(previous.prefix(committed))) {
            let common = zip(deliveredTokens, words).prefix { $0.0 == $0.1 }.count
            if common > 0 {
                let rebasedFresh = unseenRevisionWords(words, against: deliveredTokens)
                previous = words
                committed = common
                previouslyStablePrefix = words.count
                rejectedText = ""
                rejectionReason = ""
                if !rebasedFresh.isEmpty {
                    previous = words
                    committed = words.count
                    safePrefixCount = committed
                    deliveredTokens.append(contentsOf: rebasedFresh)
                    lastDiagnostic = "rawText=\(text.debugDescription) revisionInsertedWords=\(rebasedFresh.joined(separator: " ").debugDescription) committedWords=\(committed) incrementalCursor=\(committed)"
                    return rebasedFresh.joined(separator: " ")
                }
            } else {
                rejectedText = text
                rejectionReason = "revision_without_safe_frontier"
                lastDiagnostic = "rawText=\(text.debugDescription) ambiguousRevision=true committedWords=\(committed) incrementalCursor=\(committed)"
                return ""
            }
        }
        var stable = 0
        while stable < min(previous.count, words.count), previous[stable] == words[stable] { stable += 1 }
        previous = words
        safePrefixCount = stable
        // A prefix observed once is still provisional. Commit only the prefix
        // that was also stable in the preceding recognition update; this keeps
        // a later ASR revision from skipping words behind the cursor.
        let end = final ? words.count : min(stable, previouslyStablePrefix)
        let fresh = end > committed ? words[committed..<end].joined(separator: " ") : ""
        let pending = end < words.count ? words[end...].joined(separator: " ") : ""
        lastDiagnostic = "rawText=\(text.debugDescription) previousPartial=\(previousText.debugDescription) stablePrefix=\(words.prefix(stable).joined(separator: " ").debugDescription) newStableWords=\(fresh.debugDescription) pendingUnstableWords=\(pending.debugDescription) committedWords=\(committed) incrementalCursor=\(end)"
        previouslyStablePrefix = stable
        guard end > committed else { return "" }
        committed = end
        deliveredTokens.append(contentsOf: words[committed - fresh.split(whereSeparator: { $0.isWhitespace }).count..<committed])
        return fresh
    }
    public mutating func flush() -> String { update(previous.joined(separator: " "), final: true) }
    public mutating func reset() { previous = []; safePrefixCount = 0; committed = 0; previouslyStablePrefix = 0; deliveredTokens = []; lastDiagnostic = ""; rejectedText = ""; rejectionReason = "" }

    private func unseenRevisionWords(_ words: [String], against delivered: [String]) -> [String] {
        guard !words.isEmpty else { return [] }
        guard !delivered.isEmpty else { return words }
        var matches = Set<Int>()
        var cursor = 0
        for word in words {
            if let index = delivered[cursor...].firstIndex(of: word) {
                matches.insert(index)
                cursor = index + 1
            }
        }
        var used = Set<Int>()
        cursor = 0
        return words.enumerated().compactMap { index, word in
            if let deliveredIndex = delivered[cursor...].firstIndex(of: word), !used.contains(deliveredIndex) {
                used.insert(deliveredIndex); cursor = deliveredIndex + 1; return nil
            }
            return word
        }
    }
}
