import Foundation

/// Model assets are kept outside the application bundle so a future GGUF runtime
/// can download/remove them without shipping a multi-hundred-megabyte app.
struct LocalLessonAIModelDescriptor: Sendable, Hashable {
    let id: String
    let displayName: String
    let filename: String
    let expectedBytes: Int
}

actor LocalLessonAIModelStore {
    static let shared = LocalLessonAIModelStore()
    let descriptor = LocalLessonAIModelDescriptor(id: "qwen3-0.6b-q4_k_m", displayName: "Qwen3 0.6B Instruct (Q4_K_M)", filename: "Qwen3-0.6B-Q4_K_M.gguf", expectedBytes: 396_705_472)
    let downloadURL = URL(string: "https://huggingface.co/unsloth/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q4_K_M.gguf")!

    private var modelURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("ClearClass/Models", isDirectory: true).appendingPathComponent(descriptor.filename)
    }

    func isAvailable() -> Bool {
        guard let values = try? modelURL.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize else { return false }
        return size > 100_000_000
    }

    func localURL() -> URL? { isAvailable() ? modelURL : nil }

    func remove() throws {
        if FileManager.default.fileExists(atPath: modelURL.path) { try FileManager.default.removeItem(at: modelURL) }
    }

    func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let request = URLRequest(url: downloadURL, cachePolicy: .reloadIgnoringLocalCacheData)
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LessonAIProviderError.invalidOutput }
        let total = max(Int64(response.expectedContentLength), Int64(descriptor.expectedBytes))
        let temporaryURL = modelURL.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: temporaryURL)
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temporaryURL)
        var received: Int64 = 0
        var buffer = Data(); buffer.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer); received += Int64(buffer.count); buffer.removeAll(keepingCapacity: true)
                progress(min(0.99, Double(received) / Double(total)))
            }
        }
        if !buffer.isEmpty { try handle.write(contentsOf: buffer); received += Int64(buffer.count) }
        try handle.close()
        let size = received
        guard size > 380_000_000 else { throw LessonAIProviderError.invalidOutput }
        try? FileManager.default.removeItem(at: modelURL)
        try FileManager.default.moveItem(at: temporaryURL, to: modelURL)
        progress(1)
    }
}

/// Boundary for the optional llama.cpp/Metal bridge. Implementations must keep
/// inference off the main actor and return UTF-8 text only.
protocol LocalLessonLLMRuntime: Sendable {
    func generate(prompt: String, contextSize: Int) async throws -> String
}

final class LocalLlamaRuntime: LocalLessonLLMRuntime, @unchecked Sendable {
    private let bridge = ClearClassLlamaBridge()
    private let lock = NSLock()
    private let modelURL: URL?
    init(modelURL: URL? = nil) { self.modelURL = modelURL }
    func generate(prompt: String, contextSize: Int) async throws -> String {
        try await Task.detached(priority: .utility) { [bridge, lock, modelURL] in
            try Task.checkCancellation()
            lock.lock(); defer { lock.unlock() }
            if let modelURL { try bridge.loadModel(atPath: modelURL.path) }
            return try bridge.generate(prompt, maxTokens: 512)
        }.value
    }
    var metalSupported: Bool { bridge.metalSupported }
}

/// Small, deterministic offline fallback. It is intentionally extractive: it never
/// invents facts and remains useful on devices where a downloadable LLM is absent.
/// The runtime boundary is ready for a llama.cpp/GGUF adapter without touching UI.
struct LocalLessonAIProvider: LessonAIProvider {
    let identifier = "local.llama.cpp.qwen3-0.6b"
    private let modelStore = LocalLessonAIModelStore.shared

    func analyze(transcript: String) async throws -> LessonAIAnalysis {
        try Task.checkCancellation()
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count >= 8 else {
            return LessonAIAnalysis(generatedAt: Date(), providerID: identifier, isInsufficient: true, summary: "A transcrição é insuficiente para criar uma análise fiável.", importantPoints: [], concepts: [], tasks: [], reviewQuestions: [])
        }
        if let modelURL = await modelStore.localURL() {
            do {
                let runtime = LocalLlamaRuntime(modelURL: modelURL)
                let chunks = Self.chunks(text, size: 750)
                var extracts: [String] = []
                for (index, chunk) in chunks.enumerated() {
                    let prompt = Self.chunkPrompt(chunk, index: index + 1, total: chunks.count)
                    #if DEBUG
                    print("LOCAL_AI_CHUNK_PROMPT[\(index + 1)]\\n\(prompt)")
                    #endif
                    let raw = try await runtime.generate(prompt: prompt, contextSize: 4096)
                    #if DEBUG
                    print("LOCAL_AI_CHUNK_RAW[\(index + 1)]\\n\(raw)")
                    #endif
                    if let extraction = Self.parseExtraction(raw) { extracts.append(extraction) }
                }
                guard !extracts.isEmpty else { throw LessonAIProviderError.invalidOutput }
                let synthesis = try await runtime.generate(prompt: Self.synthesisPrompt(extracts), contextSize: 4096)
                #if DEBUG
                print("LOCAL_AI_SYNTHESIS_RAW\\n\(synthesis)")
                #endif
                if let parsed = Self.parse(synthesis) {
                    #if DEBUG
                    print("LOCAL_AI_FINAL\\n\(parsed.summary)")
                    #endif
                    return parsed
                }
            } catch {
                // The extractive path below is deliberately the only fallback.
            }
            _ = modelURL
        }
        let sentences = Self.sentences(text)
        let points = Array(sentences.prefix(5))
        let concepts = sentences.filter { $0.localizedCaseInsensitiveContains("é ") || $0.localizedCaseInsensitiveContains("significa") || $0.localizedCaseInsensitiveContains(":") }.prefix(5).map { $0 }
        let tasks = sentences.filter { sentence in
            let s = sentence.lowercased()
            return s.contains("tpc") || s.contains("trabalho") || s.contains("exercício") || s.contains("estudar") || s.contains("para casa")
        }.prefix(5).map { $0 }
        let questions = Array(points.prefix(4)).map { "O que significa: \($0)?" }
        let summary = sentences.prefix(3).joined(separator: " ")
        let result = LessonAIAnalysis(generatedAt: Date(), providerID: "local.extractive.fallback", isInsufficient: false, summary: summary, importantPoints: points, concepts: concepts, tasks: tasks, reviewQuestions: questions)
        try Self.validate(result)
        return result
    }

    private static func sentences(_ text: String) -> [String] {
        text.split(whereSeparator: { ".!?".contains($0) }).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func prompt(for transcript: String) -> String {
        """
        <|im_start|>system
        És um assistente de estudo em português europeu. Analisa exclusivamente a transcrição fornecida. Não inventes factos. Responde APENAS com JSON válido, sem markdown, usando exatamente estas chaves: summary (string), importantPoints (array de strings), concepts (array de strings), tasks (array de strings), reviewQuestions (array de strings). Se não houver tarefas ou conceitos, usa arrays vazios.<|im_end|>
        <|im_start|>user
        TRANSCRIÇÃO:
        \(transcript)
        <|im_end|>
        <|im_start|>assistant
        """
    }

    private static func chunks(_ text: String, size: Int) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var result: [String] = []; var current: [String] = []
        for word in words {
            current.append(word)
            if current.count >= size && (word.hasSuffix(".") || word.hasSuffix("?") || word.hasSuffix("!")) {
                result.append(current.joined(separator: " ")); current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { result.append(current.joined(separator: " ")) }
        return result
    }

    private static func chunkPrompt(_ chunk: String, index: Int, total: Int) -> String {
        """
        <|im_start|>system
        Analisa este excerto de uma aula em português europeu. Usa exclusivamente o texto. Ignora repetições, erros óbvios de transcrição e conversa irrelevante. Responde apenas JSON válido com as chaves facts, concepts, examples, tasks, studyPoints, cada uma array de strings. Não uses <think> nem markdown.<|im_end|>
        <|im_start|>user
        /no_think
        Excerto \(index)/\(total):
        \(chunk)
        <|im_end|>
        <|im_start|>assistant
        """
    }

    private static func synthesisPrompt(_ extracts: [String]) -> String {
        """
        <|im_start|>system
        És um professor a preparar apontamentos em português europeu. Baseia-te exclusivamente nas extrações abaixo, preservando a ordem e ignorando repetições. Produz apenas JSON válido com summary (string detalhada do que foi ensinado), importantPoints, concepts, tasks e reviewQuestions (arrays de strings). Não inventes informação. Não uses <think> nem markdown.<|im_end|>
        <|im_start|>user
        /no_think
        EXTRAÇÕES:
        \(extracts.joined(separator: "\n"))
        <|im_end|>
        <|im_start|>assistant
        """
    }

    private static func parse(_ raw: String) -> LessonAIAnalysis? {
        var json = raw.replacingOccurrences(of: #"(?s)<think>.*?</think>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```") {
            json = json.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = json.firstIndex(of: "{"), let end = json.lastIndex(of: "}"), start < end {
            json = String(json[start...end])
        }
        guard let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(LocalAnalysisPayload.self, from: data),
              !payload.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              payload.importantPoints.count <= 8,
              payload.concepts.count <= 8,
              payload.tasks.count <= 8,
              payload.reviewQuestions.count <= 8 else { return nil }
        return LessonAIAnalysis(generatedAt: Date(), providerID: "local.llama.cpp.qwen3-0.6b", isInsufficient: false, summary: payload.summary, importantPoints: payload.importantPoints, concepts: payload.concepts, tasks: payload.tasks, reviewQuestions: payload.reviewQuestions)
    }

    private struct LocalAnalysisPayload: Codable {
        let summary: String
        let importantPoints: [String]
        let concepts: [String]
        let tasks: [String]
        let reviewQuestions: [String]
    }

    private struct ExtractionPayload: Codable {
        let facts: [String]; let concepts: [String]; let examples: [String]; let tasks: [String]; let studyPoints: [String]
    }

    private static func parseExtraction(_ raw: String) -> String? {
        var cleaned = raw.replacingOccurrences(of: #"(?s)<think>.*?</think>"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") { cleaned = String(cleaned[start...end]) }
        guard let data = cleaned.data(using: .utf8), let value = try? JSONDecoder().decode(ExtractionPayload.self, from: data) else { return nil }
        return (["FACTOS:"] + value.facts + ["CONCEITOS:"] + value.concepts + ["EXEMPLOS:"] + value.examples + ["TAREFAS:"] + value.tasks + ["ESTUDO:"] + value.studyPoints).joined(separator: "\n")
    }

    private static func validate(_ result: LessonAIAnalysis) throws {
        guard !result.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              result.importantPoints.count <= 8,
              result.concepts.count <= 8,
              result.tasks.count <= 8,
              result.reviewQuestions.count <= 8 else { throw LessonAIProviderError.invalidOutput }
    }
}
