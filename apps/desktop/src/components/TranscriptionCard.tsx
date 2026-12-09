import type { MicSource } from "../hooks/usePhoneLink";
import type { TranscriptionSession } from "../hooks/useTranscription";
import type { SignalSample } from "../engines/asr";
import { Icon } from "./Icon";

interface Props {
  session: TranscriptionSession;
  /** VAD a partir do nível real do microfone (0..1). */
  speechDetected: boolean;
  /** Fonte de captação escolhida: microfone do Mac ou iPhone por Wi-Fi. */
  micSource: MicSource;
  onStartListening?: () => Promise<void>;
  onStopListening?: () => void;
}

export function TranscriptionCard({ session, speechDetected, micSource, onStartListening, onStopListening }: Props) {
  const active = session.activeProvider;

  return (
    <section className="glass card live-card">
      <div className="card__head">
        <div className="panel-title">
          <span className="panel-icon"><Icon name="mic" /></span><div>
          <h2>Transcrição em direto</h2>
          <p>Converte a tua voz e o ambiente em texto, em tempo real.</p></div>
        </div>
        <span className={`chip ${session.status === "listening" ? "chip--on" : ""}`} aria-live="polite">
          {session.status === "listening"
            ? session.partial ? "A transcrever" : "A ouvir"
            : session.status === "error" ? "Erro" : "Parado"}
        </span>
      </div>

      <div className="row row--end live-controls">
        <label className="field field--inline">
          <span>Motor</span>
          <select value={session.providerId} onChange={(event) => session.selectProvider(event.target.value)}>
            {session.providers.map((provider) => (
              <option key={provider.id} value={provider.id}>
                {provider.label}
              </option>
            ))}
          </select>
        </label>
        <button
          type="button"
          className={`btn ${session.status === "listening" ? "btn--ghost" : "btn--primary"}`}
          onClick={() =>
            session.status === "listening"
              ? onStopListening ? onStopListening() : session.stop()
              : onStartListening
                ? void onStartListening()
                : void session.start(session.providerId, micSource === "iphone" ? "phone" : "mic")
          }
        >
          <Icon name="mic" />{session.status === "listening" ? "Parar" : "Começar a ouvir"}
        </button>
        <button type="button" className="btn btn--tiny btn--ghost" onClick={session.clear}>
          <Icon name="trash" />Limpar
        </button>
          <label className="field field--inline field--tight">
            <span>Perfil</span>
            <select value={session.profile} onChange={(event) => session.setProfile(event.target.value)}>
              <option value="original">Original</option>
              <option value="gain">Ganho (AGC)</option>
              <option value="denoise">Denoise + ganho</option>
            </select>
          </label>
      </div>

      {active && !active.usesMicrophone && (
        <p className="note note--warn">
          Este motor não ouve o microfone: está a simular texto. Para transcrever a tua voz escolhe «Whisper local».
        </p>
      )}

      {active && !active.runsLocally && (
        <p className="note note--warn">
          Este motor não é local: o áudio pode sair do dispositivo. O caminho local é o Whisper (motor Rust) ou o
          Apple Speech no iPhone.
        </p>
      )}

      <div className="signal">
        <div className="signal__row">
          <span className={`signal__badge signal__badge--${signalQuality(session.signal).tone}`}>
            {signalQuality(session.signal).label}
          </span>

        </div>
        <div className="signal__values">
          <span><b>RMS</b> {formatDbfs(session.signal?.rmsDbfs)}</span>
          <span><b>Pico</b> {formatDbfs(session.signal?.peakDbfs)}</span>
          <span><b>SNR</b> {session.signal ? `${Math.round(session.signal.snrDb)} dB` : "—"}</span>
          {(session.signal?.clippedSamples ?? 0) > 0 && <span className="signal__clip">clipping</span>}
        </div>
        <div className="signal__bar">
          <span
            style={{ width: `${signalQuality(session.signal).fill}%` }}
            className={`signal__fill signal__fill--${signalQuality(session.signal).tone}`}
          />
        </div>
      </div>

      <div className={`vad ${speechDetected ? "vad--on" : ""}`} aria-live="polite">
        <span className="vad__dot" />
        {speechDetected ? "Fala detetada (medidor de entrada)" : "Sem fala — microfone ligado na coluna da direita"}
      </div>

      <p className="note">
        Entrada: {micSource === "iphone" ? "iPhone 13 Pro por Wi-Fi (mesmo sidecar Whisper)" : "microfone do Mac"}.
      </p>

      <div className="transcript">
        {session.partial && <p className="seg seg--partial">{session.partial.text}<span className="caret">▍</span></p>}
        {!session.partial && session.segments.length === 0 && <p className="transcript-placeholder">A transcrição vai aparecer aqui...</p>}
        {session.segments.map((segment) => (
          <article key={segment.id} className="seg">
            <p className="seg__text">{segment.text}</p>
            <div className="seg__meta">
              <span>{formatTime(segment.startedAtMs)}</span>
              <span>{Math.round((segment.endedAtMs - segment.startedAtMs) / 100) / 10}s</span>
              <span className={segment.confidence >= 0.7 ? "conf conf--good" : "conf"}>
                confiança {Math.round(segment.confidence * 100)}%
              </span>
            </div>
          </article>
        ))}
      </div>

      <div className="voice-wave" aria-hidden="true">{Array.from({length: 43}, (_, i) => <span key={i} style={{height: `${speechDetected ? 5 + ((i * 13) % 27) : [4,4,4,4,5,8,18,30,23,17,11,8,5,4,4,4,4,4,4,4,4,4,4,12,29,24,17,10,7,5,4,4,4,4,12,6,4,4,4,4,4,4,4][i]}px`}} />)}</div>
      {session.latencyMs !== null && (
        <p className="note" aria-live="polite">Latência até ao texto final: {session.latencyMs} ms (medida desde o fim do segmento).</p>
      )}
      {session.error && <p className="note note--error">{session.error}</p>}
      <p className="note">
        Partial aparece imediatamente; só o segmento final é confirmado e, na Fase 3, enviado ao TTS.
      </p>
    </section>
  );
}

/** Classificação heurística do SNR: descreve o sinal, não a precisão do texto. */
function signalQuality(sample: SignalSample | null): { label: string; tone: string; fill: number } {
  if (!sample) return { label: "Sem sinal", tone: "idle", fill: 0 };
  const snr = sample.snrDb;
  if (snr >= 15) return { label: "Sinal bom", tone: "good", fill: Math.min(100, 40 + snr * 3) };
  if (snr >= 8) return { label: "Sinal razoável", tone: "ok", fill: 30 + snr * 2 };
  return { label: "Sinal fraco", tone: "weak", fill: Math.max(8, snr * 3) };
}

function formatDbfs(value: number | undefined): string {
  if (value === undefined) return "—";
  return `${value.toFixed(1)} dBFS`;
}

function formatTime(ms: number): string {
  const total = Math.floor(ms / 1000);
  const minutes = Math.floor(total / 60);
  const seconds = total % 60;
  return `${minutes}:${seconds.toString().padStart(2, "0")}`;
}
