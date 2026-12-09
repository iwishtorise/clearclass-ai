import Foundation

/// Tracks tokens already handed to the aggregator for each ASR pass.
/// It only removes an observed overlap; extra equal words remain legitimate.
public struct DeliveredTokenFrontier {
    private var delivered: [UUID: [String]] = [:]
    public init() {}

    public mutating func reconcile(_ text: String, passID: UUID) -> String {
        let incoming = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !incoming.isEmpty else { return "" }
        let prior = delivered[passID] ?? []
        let overlap = longestPrefixOverlap(prior, incoming)
        let fresh = incoming.dropFirst(overlap)
        guard !fresh.isEmpty else { return "" }
        delivered[passID, default: []].append(contentsOf: fresh)
        return fresh.joined(separator: " ")
    }

    public func deliveredTokens(for passID: UUID) -> [String] { delivered[passID] ?? [] }
    public mutating func reset(passID: UUID) { delivered[passID] = [] }
    public mutating func reset() { delivered.removeAll() }

    private func longestPrefixOverlap(_ prior: [String], _ incoming: [String]) -> Int {
        guard !prior.isEmpty else { return 0 }
        let maxCount = min(prior.count, incoming.count)
        if incoming.count <= prior.count && Array(prior.prefix(incoming.count)) == incoming { return incoming.count }
        return (1...maxCount).reversed().first { Array(prior.prefix($0)) == Array(incoming.prefix($0)) } ?? 0
    }
}
