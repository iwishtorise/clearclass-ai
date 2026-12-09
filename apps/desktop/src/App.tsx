import { useEffect, useRef, useState } from "react";
import { useAudioSession } from "./hooks/useAudioSession";
import { useTranscription } from "./hooks/useTranscription";
import { NoiseCard } from "./components/NoiseCard";
import { DeviceCard } from "./components/DeviceCard";
import { TranscriptionCard } from "./components/TranscriptionCard";
import { AssistantCard } from "./components/AssistantCard";
import { useVoiceAssistant } from "./hooks/useVoiceAssistant";
import { usePhoneLink } from "./hooks/usePhoneLink";
import { EnergyVad } from "./engines/vad";
import { autoSpeechBlockedReason } from "./engines/privacy";
import { PhysicalBenchmarkCard } from "./components/PhysicalBenchmarkCard";
import { Icon } from "./components/Icon";

const PHASES = [
  { id: 1, label: "Desktop MVP", state: "feita" },
  { id: 2, label: "Reconhecimento PT-PT", state: "parcial" },
  { id: 3, label: "Voice Assistant", state: "ativa" },
  { id: 4, label: "iPhone", state: "núcleo pronto" },
  { id: 5, label: "Sony", state: "investigação" },
  { id: 6, label: "Validação", state: "contínua" },
] as const;

export default function App() {
  const audio = useAudioSession();
  const transcription = useTranscription();
  const blockedReason = autoSpeechBlockedReason({
    providerLabel: transcription.activeProvider?.label ?? null,
    runsLocally: transcription.activeProvider?.runsLocally ?? false,
    listening: transcription.status === "listening",
  });
  const phone = usePhoneLink();
  const assistant = useVoiceAssistant(transcription.segments, audio.setDucked, audio.prepareVoice, blockedReason === null);
  const vadRef = useRef(new EnergyVad());
  const [speechDetected, setSpeechDetected] = useState(false);
  const micLevel = phone.source === "iphone" ? phone.level : audio.micLevel;

  useEffect(() => {
    const event = vadRef.current.push(micLevel, performance.now());
    if (event === "speech-start") setSpeechDetected(true);
    if (event === "speech-end") setSpeechDetected(false);
  }, [micLevel]);

  const stopCapture = () => {
    transcription.stop();
    audio.disableMic();
    phone.stopCapture();
    assistant.stop();
    setSpeechDetected(false);
  };

  const startListening = async () => {
    await transcription.start(transcription.providerId, phone.source === "iphone" ? "phone" : "mic");
    // O clique em “Começar a ouvir” é o gesto do utilizador: prepara também
    // o AudioContext e liga a leitura automática para os finais desta sessão.
    if (transcription.providerId === "local") await assistant.setEnabled(true);
  };

  return (
    <div className="app">
      <header className="topbar">
        <div className="brand">
          <svg className="brand__mark" viewBox="0 0 40 40" fill="none" aria-hidden="true">
            <path d="M7 17v6m7-12v18m6-23v28m6-23v18m7-12v6" stroke="currentColor" strokeWidth="2.5" strokeLinecap="round" />
          </svg>
          <div>
            <h1>ClearClass AI</h1>
            <p>Assistência auditiva local</p>
          </div>
        </div>
        <nav className="sidebar-nav" aria-label="Navegação principal">
          <a href="#direto" className="is-current"><Icon name="mic" />Em direto</a>
          <a href="#teste"><Icon name="test" />Teste físico ASR</a>
          <a href="#audio"><Icon name="headphones" />Áudio e mascaramento</a>
          <a href="#voz"><Icon name="wave" />Voz (TTS)</a>
          <a href="#diagnostico"><Icon name="chart" />Diagnóstico</a>
          <a href="#definicoes"><Icon name="settings" />Definições</a>
        </nav>
        <div className="system-status"><span className={phone.bridgeOnline ? "online-dot" : "offline-dot"} /><div>Sistema<span>{phone.bridgeOnline ? "Online" : "Offline"}</span><small>Whisper · TTS · DSP</small></div></div>
      </header>

      <main className="layout">
        <div className="workspace-transcript" id="direto">
          <TranscriptionCard session={transcription} speechDetected={speechDetected} micSource={phone.source} onStartListening={startListening} onStopListening={stopCapture} />
        </div>
        <div className="workspace-device" id="definicoes">
          <DeviceCard session={audio} phone={phone} onStopCapture={stopCapture} />
        </div>
        <div className="workspace-noise" id="audio">
          <NoiseCard session={{ ...audio, panic: () => { assistant.stop(); audio.panic(); } }} />
        </div>
        <div className="workspace-voice" id="voz">
          <AssistantCard assistant={assistant} segments={transcription.segments} blockedReason={blockedReason} />
        </div>
        <div className="workspace-test" id="teste">
          <PhysicalBenchmarkCard session={transcription} audio={audio} segments={transcription.segments} />
        </div>
        <details className="workspace-diagnostics glass" id="diagnostico">
          <summary><span>Diagnóstico</span><span className="summary-hint">Abrir ferramentas</span></summary>
          <section className="glass card card--compact">
            <p className="eyebrow">Roadmap</p>
            <ul className="phases">
              {PHASES.map((phase) => (
                <li key={phase.id} className={`phase phase--${phase.state === "ativa" ? "active" : "idle"}`}>
                  <span className="phase__id">{phase.id}</span>
                  <span className="phase__label">{phase.label}</span>
                  <span className="phase__state">{phase.state}</span>
                </li>
              ))}
            </ul>
          </section>
        </details>
      </main>

      <footer className="footer">
        <p>
          Volume limitado a 40% com limiter · sem amplificação automática · silêncio imediato sempre disponível
        </p>
        <p className="footer__muted">
          O ANC dos Sony faz o isolamento principal. O mascaramento é o mínimo necessário e nunca sobe sozinho.
        </p>
      </footer>
    </div>
  );
}
