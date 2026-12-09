import SwiftUI
import ClearClassCore

struct DiagnosticsView: View {
    @ObservedObject var asr: SpeechRecognitionEngine
    @ObservedObject var speechQueue: SerialSpeechQueue
    @State private var starting = false

    private var isRunning: Bool {
        starting || speechQueue.diagnosticBenchmarkRunning
    }

    private var completedCount: Int {
        speechQueue.diagnosticResults.filter { !$0.cancelled && $0.finished != nil }.count
    }

    private var summary: String? {
        guard speechQueue.diagnosticBenchmarkComplete else { return nil }
        let cancelled = speechQueue.diagnosticResults.filter(\.cancelled).count
        return cancelled == 0
            ? "Diagnóstico concluído: \(completedCount) de 10 testes passaram."
            : "Diagnóstico concluído: \(completedCount) passaram e \(cancelled) falharam."
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                Image(systemName: isRunning ? "waveform" : "stethoscope")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(ClearClassTheme.pink)
                    .symbolEffect(.variableColor.iterative, isActive: isRunning)

                VStack(spacing: 8) {
                    Text(isRunning ? "A verificar áudio e voz…" : "Verificar áudio e voz")
                        .font(.title2.weight(.semibold))

                    Text(summary ?? "Executa um teste completo de reconhecimento e reprodução de voz.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }

                Form {
                    Section("Captação ASR") {
                        LabeledContent("Microfone ativo", value: asr.diagnosticMicrophoneActive)
                        LabeledContent("Input route", value: asr.diagnosticInputRoute.isEmpty ? "—" : asr.diagnosticInputRoute)
                        LabeledContent("Sample rate", value: asr.diagnosticSampleRate)
                        LabeledContent("ASR locale", value: asr.diagnosticASRLocale)
                        if !asr.diagnosticLastError.isEmpty {
                            Text(asr.diagnosticLastError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .frame(maxWidth: 360, maxHeight: 180)

                Button(action: toggleDiagnostic) {
                    HStack(spacing: 10) {
                        if isRunning {
                            Image(systemName: "stop.fill")
                        }
                        Text(isRunning ? "Parar diagnóstico" : "Executar diagnóstico")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(isRunning ? .red : ClearClassTheme.pink)
                .disabled(!isRunning && asr.status == .listening)
                .frame(maxWidth: 360)

                Spacer()
            }
            .padding(24)
            .navigationTitle("Diagnóstico")
            .onChange(of: speechQueue.diagnosticBenchmarkComplete) { _, complete in
                guard complete, asr.diagnosticASRMode else { return }
                asr.stop()
                asr.diagnosticASRMode = false
                starting = false
            }
        }
    }

    private func toggleDiagnostic() {
        if isRunning {
            stopDiagnostic()
        } else {
            runDiagnostic()
        }
    }

    private func runDiagnostic() {
        starting = true
        asr.diagnosticASRMode = true
        asr.benchmarkMode = true
        asr.start()

        Task { @MainActor in
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(100))
                if asr.status == .listening {
                    speechQueue.startDiagnosticBenchmark()
                    return
                }
            }

            starting = false
            asr.diagnosticASRMode = false
        }
    }

    private func stopDiagnostic() {
        speechQueue.cancel()
        asr.stop()
        asr.diagnosticASRMode = false
        asr.benchmarkMode = false
        starting = false
    }
}
