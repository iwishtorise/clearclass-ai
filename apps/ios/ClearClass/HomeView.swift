import SwiftUI
import ClearClassCore

struct HomeView: View {
    @ObservedObject var asr: SpeechRecognitionEngine
    @ObservedObject var speechQueue: SerialSpeechQueue
    @ObservedObject var noise: NoiseGenerator
    let liveText: String
    let stableText: String
    let sessionActive: Bool
    let sessionPaused: Bool
    let elapsed: TimeInterval
    @Binding var voiceEnabled: Bool
    let onStartLesson: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onEndLesson: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) { ClearClassLogo(); Text("ClearClass AI") }
                        .font(.largeTitle.bold())
                        .foregroundStyle(ClearClassTheme.pinkLight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Assistência auditiva local").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)

                    GlassCard {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Label(statusLabel, systemImage: statusIcon)
                                    .foregroundStyle(sessionActive && !sessionPaused ? ClearClassTheme.pinkLight : .secondary)
                                Spacer()
                                if sessionActive { Text(elapsed.lessonDurationLabel).font(.title3.monospacedDigit().weight(.semibold)).foregroundStyle(ClearClassTheme.pinkLight) }
                            }
                            Text(liveText.isEmpty ? (sessionPaused ? "Aula pausada" : "A aguardar transcrição…") : liveText).frame(maxWidth: .infinity, alignment: .leading)
                            if !stableText.isEmpty { Text(stableText).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
                            if !sessionActive {
                                Button("Começar aula", action: onStartLesson).buttonStyle(.borderedProminent).tint(ClearClassTheme.pink)
                            } else {
                                HStack(spacing: 10) {
                                    Button(sessionPaused ? "Retomar" : "Pausar", action: sessionPaused ? onResume : onPause).buttonStyle(.borderedProminent).tint(ClearClassTheme.pink)
                                    Button("Terminar aula", action: onEndLesson).buttonStyle(.bordered)
                                }
                            }
                            Toggle("Joana", isOn: $voiceEnabled).tint(ClearClassTheme.pink)
                            Text(speechQueue.message).font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    GlassCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Som de fundo").font(.headline)
                            Text(noise.profile.label)
                            Slider(value: Binding(get: { noise.volumePercent }, set: noise.setVolume))
                            Text("Volume \(Int(noise.volumePercent))% · máximo \(Int(Policy.volumeCeilingPercent))%").font(.caption).foregroundStyle(.secondary)
                            Button(noise.isRunning ? "Parar ruído" : "Começar ruído") { noise.isRunning ? noise.stop() : noise.start() }.buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("Principal")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var statusLabel: String {
        if !sessionActive { return "Pronto para a aula" }
        return sessionPaused ? "Aula pausada" : "A ouvir"
    }

    private var statusIcon: String {
        if !sessionActive { return "book.closed" }
        return sessionPaused ? "pause.circle" : "mic.fill"
    }
}
