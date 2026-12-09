import type { TranscriptSegment } from "@shared/types";
import type { VoiceAssistant } from "../hooks/useVoiceAssistant";

interface Props {
  assistant: VoiceAssistant;
  segments: TranscriptSegment[];
  /** null = a fala automática está permitida. */
  blockedReason: string | null;
}

export function AssistantCard({ assistant, segments, blockedReason }: Props) {
  const latest = segments[0] ?? null;

  return (
    <section className="glass card">
      <div className="card__head">
        <div>
          <p className="eyebrow">Camada 3 · Voice Assistant</p>
          <h2>Voz sintetizada</h2>
        </div>
        <span className={`chip ${assistant.phase !== "Pronto" ? "chip--on" : ""}`}>
          {assistant.phase !== "Pronto" ? assistant.phase : assistant.enabled ? "Ligado" : "Desligado"}
        </span>
      </div>

      <label className={`toggle ${blockedReason ? "toggle--blocked" : ""}`}>
        <input
          type="checkbox"
          checked={assistant.enabled && blockedReason === null}
          disabled={blockedReason !== null}
          onChange={(event) => assistant.setEnabled(event.target.checked)}
        />
        <span>
          Falar cada frase final
          <em>Ducking automático: o ruído desce enquanto a voz fala</em>
        </span>
      </label>

      {blockedReason && <p className="note note--warn">{blockedReason}</p>}

      <label className="field">
        <span>Voz (PT-PT)</span>
        <select value={assistant.voiceId} onChange={(event) => assistant.setVoiceId(event.target.value)}>
          {assistant.voices.length === 0 && <option value="">Sem vozes portuguesas instaladas</option>}
          {assistant.voices.map((voice) => (
            <option key={voice.id} value={voice.id}>
              {voice.label}
            </option>
          ))}
        </select>
      </label>

      <label className="slider">
        <span className="slider__label">
          Velocidade da voz
          <output>{assistant.rate.toFixed(2)}×</output>
        </span>
        <input
          type="range"
          min={0.8}
          max={2}
          step={0.05}
          value={assistant.rate}
          onChange={(event) => assistant.setRate(Number(event.target.value))}
        />
      </label>
      <div className="row" aria-label="Presets de velocidade">
        {[1, 1.25, 1.4, 1.6, 1.8, 2].map((value) => (
          <button
            key={value}
            type="button"
            className={`btn btn--tiny ${Math.abs(assistant.rate - value) < 0.01 ? "btn--primary" : "btn--ghost"}`}
            onClick={() => assistant.setRate(value)}
          >
            {value.toFixed(2).replace(/0$/, "")}×
          </button>
        ))}
      </div>

      <div className="row">
        <button
          type="button"
          className="btn btn--ghost"
          disabled={!latest}
          onClick={() => (latest ? assistant.replay(latest.text) : undefined)}
        >
          Repetir última frase
        </button>
        <button type="button" className="btn btn--ghost" onClick={assistant.test}>Testar voz</button>
        <button type="button" className="btn btn--danger" onClick={assistant.stop}>
          Parar voz
        </button>
      </div>

      {assistant.lastText && <p className="note">Última frase: “{assistant.lastText}”</p>}
      <p className="note">
        Só frases finais são sintetizadas — nunca texto provisório. {assistant.spokenCount} frase(s) reproduzida(s).
      </p>
      <p className="note">
        {assistant.voices.length} voz(es) PT-PT disponíveis · {assistant.pending} na fila
        {assistant.diagnostic && ` · WAV ${assistant.diagnostic.duration.toFixed(2)} s · TTS ${assistant.diagnostic.latency} ms · AudioContext ${assistant.diagnostic.state}`}
      </p>
      {assistant.error && <p className="note note--error">{assistant.error}</p>}
    </section>
  );
}
