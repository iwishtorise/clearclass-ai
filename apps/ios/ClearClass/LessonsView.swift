import SwiftUI

struct LessonsView: View {
    @ObservedObject var store: LessonSessionStore

    var body: some View {
        NavigationStack {
            Group {
                if store.lessons.isEmpty {
                    ContentUnavailableView("Ainda não há aulas", systemImage: "book.closed", description: Text("As aulas terminadas aparecem aqui e ficam guardadas neste iPhone."))
                } else {
                    List {
                        ForEach(store.lessons) { lesson in
                            NavigationLink(value: lesson) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(lesson.title).font(.headline)
                                    HStack(spacing: 8) {
                                        Text(lesson.startedAt, format: .dateTime.day().month().year().hour().minute())
                                        Text("·")
                                        Text(lesson.duration.lessonDurationLabel)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 5)
                            }
                        }
                        .onDelete(perform: store.delete)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("Aulas")
            .navigationDestination(for: LessonSession.self) { lesson in
                LessonDetailView(store: store, lesson: lesson)
            }
        }
    }
}

private struct LessonDetailView: View {
    @ObservedObject var store: LessonSessionStore
    let lesson: LessonSession
    @State private var title = ""
    @State private var showingDeleteConfirmation = false
    @State private var analysis: LessonAIAnalysis?
    @State private var generatingAnalysis = false
    @State private var analysisMessage = ""
    @State private var modelStatus = "A verificar…"
    @State private var modelProgress: Double = 0
    @State private var modelBusy = false
    private let analysisService = LessonAIAnalysisService()
    private let modelStore = LocalLessonAIModelStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Título da aula", text: $title)
                            .font(.title3.weight(.semibold))
                            .textInputAutocapitalization(.sentences)
                        HStack(spacing: 8) {
                            Text(lesson.startedAt, format: .dateTime.day().month().year().hour().minute())
                            Text("·")
                            Label(lesson.duration.lessonDurationLabel, systemImage: "clock")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Button("Guardar título") {
                            store.rename(lesson, title: title)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ClearClassTheme.pink)
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Transcrição").font(.headline)
                        Text(lesson.transcript.isEmpty ? "Sem texto reconhecido." : lesson.transcript)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Análise com IA").font(.headline)
                            Spacer()
                            if generatingAnalysis { ProgressView() }
                        }

                        if let analysis {
                            Label(analysis.providerID.contains("llama.cpp") ? "IA local · Qwen3 · offline" : "Fallback extractivo", systemImage: analysis.providerID.contains("llama.cpp") ? "cpu" : "text.magnifyingglass")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(analysis.providerID.contains("llama.cpp") ? .green : .orange)
                            Text(analysis.summary).frame(maxWidth: .infinity, alignment: .leading)
                            analysisCard("Pontos importantes", icon: "lightbulb", items: analysis.importantPoints)
                            analysisCard("Conceitos e definições", icon: "text.book.closed", items: analysis.concepts)
                            analysisCard("TPC / tarefas", icon: "checklist", items: analysis.tasks)
                            analysisCard("Perguntas de revisão", icon: "questionmark.circle", items: analysis.reviewQuestions)
                            Text("Gerado em \(analysis.generatedAt, format: .dateTime.day().month().year().hour().minute())")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Gerar novamente") { generateAnalysis(force: true) }
                                .buttonStyle(.bordered)
                        } else {
                            Text("A análise será baseada exclusivamente na transcrição desta aula e ficará guardada localmente.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("Analisar com IA") { generateAnalysis(force: false) }
                                .buttonStyle(.borderedProminent)
                                .tint(ClearClassTheme.pink)
                        }
                        if !analysisMessage.isEmpty {
                            Text(analysisMessage).font(.caption).foregroundStyle(.secondary)
                        }
                        Divider()
                        HStack {
                            Label("Modelo local", systemImage: "cpu")
                            Spacer()
                            Text(modelStatus).font(.caption).foregroundStyle(.secondary)
                        }
                        if modelBusy { ProgressView(value: modelProgress).tint(ClearClassTheme.pink) }
                        HStack {
                            Button("Descarregar modelo") { installModel() }
                                .buttonStyle(.bordered)
                                .disabled(modelBusy || modelStatus == "Instalado")
                            Button("Apagar", role: .destructive) { removeModel() }
                                .buttonStyle(.bordered)
                                .disabled(modelBusy || modelStatus != "Instalado")
                        }
                        Text("Qwen3 0.6B Q4_K_M · ~484 MB · só é descarregado por pedido explícito")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }

                if !lesson.segments.isEmpty {
                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Momentos").font(.headline)
                            ForEach(lesson.segments) { segment in
                                HStack(alignment: .top, spacing: 10) {
                                    Text(segment.offset.lessonDurationLabel)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(ClearClassTheme.pink)
                                        .frame(width: 48, alignment: .leading)
                                    Text(segment.text)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }

                Button("Apagar aula", role: .destructive) { showingDeleteConfirmation = true }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.bordered)
            }
            .padding(16)
        }
        .navigationTitle("Detalhes")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { title = lesson.title; analysis = lesson.aiAnalysis }
        .task { await refreshModelStatus() }
        .confirmationDialog("Apagar esta aula?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
            Button("Apagar", role: .destructive) { store.delete(lesson) }
            Button("Cancelar", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func analysisCard(_ title: String, icon: String, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold)).foregroundStyle(ClearClassTheme.pink)
            if items.isEmpty {
                Text("Nenhum item identificado.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(items, id: \.self) { item in
                    Label(item, systemImage: "circle.fill").labelStyle(.titleAndIcon).font(.subheadline)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(ClearClassTheme.pink.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }

    private func generateAnalysis(force: Bool) {
        guard !generatingAnalysis else { return }
        generatingAnalysis = true
        analysisMessage = ""
        if force { analysis = nil }
        let transcript = lesson.transcript
        Task { @MainActor in
            do {
                analysisMessage = "A analisar localmente…"
                let result = try await analysisService.analyze(transcript: transcript)
                analysis = result
                store.saveAnalysis(result, for: lesson.id)
                analysisMessage = result.isInsufficient ? "A transcrição é curta; não foram inventados conteúdos." : "Análise guardada nesta aula."
            } catch {
                analysisMessage = error.localizedDescription
            }
            generatingAnalysis = false
        }
    }

    private func refreshModelStatus() async {
        modelStatus = await modelStore.localURL() == nil ? "Não instalado" : "Instalado"
    }

    private func installModel() {
        guard !modelBusy else { return }
        modelBusy = true; modelProgress = 0; modelStatus = "A descarregar 0%"
        Task { @MainActor in
            do {
                try await modelStore.install { value in
                    Task { @MainActor in
                        modelProgress = value
                        modelStatus = "A descarregar \(Int(value * 100))%"
                    }
                }
                modelStatus = "Instalado"
            } catch { modelStatus = "Erro: \(error.localizedDescription)" }
            modelBusy = false
        }
    }

    private func removeModel() {
        Task { @MainActor in
            try? await modelStore.remove()
            modelStatus = "Não instalado"
        }
    }
}
