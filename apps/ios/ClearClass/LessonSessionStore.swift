import Foundation

struct LessonAIAnalysis: Codable, Hashable, Sendable {
    let generatedAt: Date
    let providerID: String
    let isInsufficient: Bool
    let summary: String
    let importantPoints: [String]
    let concepts: [String]
    let tasks: [String]
    let reviewQuestions: [String]
}

enum LessonAIProviderError: LocalizedError, Sendable {
    case notConfigured
    case invalidOutput
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Nenhum provider de IA está configurado nesta versão."
        case .invalidOutput: return "O modelo local devolveu uma análise inválida."
        case .cancelled: return "A análise foi cancelada."
        }
    }
}

struct LessonAIProgress: Sendable {
    let phase: String
    let fraction: Double
}

protocol LessonAIProvider: Sendable {
    var identifier: String { get }
    func analyze(transcript: String) async throws -> LessonAIAnalysis
}

struct UnconfiguredLessonAIProvider: LessonAIProvider {
    let identifier = "unconfigured"

    func analyze(transcript: String) async throws -> LessonAIAnalysis {
        throw LessonAIProviderError.notConfigured
    }
}

actor LessonAIAnalysisService {
    private let provider: any LessonAIProvider

    init(provider: any LessonAIProvider = LocalLessonAIProvider()) {
        self.provider = provider
    }

    func analyze(transcript: String) async throws -> LessonAIAnalysis {
        let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.split(whereSeparator: { $0.isWhitespace }).count >= 8 else {
            return LessonAIAnalysis(generatedAt: Date(), providerID: provider.identifier, isInsufficient: true, summary: "A transcrição é insuficiente para criar uma análise fiável.", importantPoints: [], concepts: [], tasks: [], reviewQuestions: [])
        }
        try Task.checkCancellation()
        return try await provider.analyze(transcript: cleaned)
    }
}

struct LessonTranscriptSegment: Codable, Identifiable, Hashable {
    let id: UUID
    let offset: TimeInterval
    let text: String
}

struct LessonSession: Codable, Identifiable, Hashable {
    let id: UUID
    var title: String
    let startedAt: Date
    var duration: TimeInterval
    var transcript: String
    var segments: [LessonTranscriptSegment]
    var aiAnalysis: LessonAIAnalysis?
}

@MainActor
final class LessonSessionStore: ObservableObject {
    @Published private(set) var lessons: [LessonSession] = []
    private let storageKey = "clearclass.lessonSessions.v1"

    init() { load() }

    func save(_ lesson: LessonSession) {
        if let index = lessons.firstIndex(where: { $0.id == lesson.id }) {
            lessons[index] = lesson
        } else {
            lessons.insert(lesson, at: 0)
        }
        persist()
    }

    func rename(_ lesson: LessonSession, title: String) {
        guard let index = lessons.firstIndex(where: { $0.id == lesson.id }) else { return }
        lessons[index].title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Aula sem título" : title.trimmingCharacters(in: .whitespacesAndNewlines)
        persist()
    }

    func saveAnalysis(_ analysis: LessonAIAnalysis, for lessonID: UUID) {
        guard let index = lessons.firstIndex(where: { $0.id == lessonID }) else { return }
        lessons[index].aiAnalysis = analysis
        persist()
    }

    func delete(at offsets: IndexSet) {
        lessons.remove(atOffsets: offsets)
        persist()
    }

    func delete(_ lesson: LessonSession) {
        lessons.removeAll { $0.id == lesson.id }
        persist()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([LessonSession].self, from: data) else { return }
        lessons = decoded.sorted { $0.startedAt > $1.startedAt }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(lessons) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

extension TimeInterval {
    var lessonDurationLabel: String {
        let total = max(0, Int(self.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
