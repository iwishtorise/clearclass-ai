import Foundation

public struct BenchmarkWERResult: Sendable {
    public let substitutions: Int
    public let deletions: Int
    public let insertions: Int
    public let referenceWords: Int
    public let wer: Double
}

public enum BenchmarkWER {
    public static func calculate(reference: String, hypothesis: String) -> BenchmarkWERResult {
        let r = reference.lowercased().split(whereSeparator: { $0.isWhitespace || ".,;:!?".contains($0) }).map(String.init)
        let h = hypothesis.lowercased().split(whereSeparator: { $0.isWhitespace || ".,;:!?".contains($0) }).map(String.init)
        var d = Array(repeating: Array(repeating: 0, count: h.count + 1), count: r.count + 1)
        for i in 0...r.count { d[i][0] = i }
        for j in 0...h.count { d[0][j] = j }
        if !r.isEmpty && !h.isEmpty {
            for i in 1...r.count { for j in 1...h.count {
                d[i][j] = r[i - 1] == h[j - 1] ? d[i - 1][j - 1] : min(d[i - 1][j - 1], min(d[i - 1][j], d[i][j - 1])) + 1
            }}
        }
        var i = r.count, j = h.count, s = 0, del = 0, ins = 0
        while i > 0 || j > 0 {
            if i > 0 && j > 0 && r[i - 1] == h[j - 1] { i -= 1; j -= 1 }
            else if i > 0 && j > 0 && d[i][j] == d[i - 1][j - 1] + 1 { s += 1; i -= 1; j -= 1 }
            else if i > 0 && d[i][j] == d[i - 1][j] + 1 { del += 1; i -= 1 }
            else { ins += 1; j -= 1 }
        }
        return BenchmarkWERResult(substitutions: s, deletions: del, insertions: ins, referenceWords: r.count, wer: Double(s + del + ins) / Double(max(1, r.count)))
    }
}
