import { NOISE_PROFILES } from "../audio/noise";
import type { AudioSession } from "../hooks/useAudioSession";

export function NoiseCard({ session }: { session: AudioSession }) {
  return (
    <section className="glass card">
      <div className="card__head">
        <div>
          <p className="eyebrow">Camada 1 · Audio Isolation</p>
          <h2>Mascaramento sonoro</h2>
        </div>
        <span className={`chip ${session.running ? "chip--on" : ""}`}>
          {session.running ? "A tocar" : session.muted ? "Silenciado" : "Parado"}
        </span>
      </div>

      <div className="profiles">
        {NOISE_PROFILES.map((item) => (
          <button
            key={item.id}
            type="button"
            className={`profile ${session.profile === item.id ? "is-active" : ""}`}
            onClick={() => session.setProfile(item.id)}
            aria-pressed={session.profile === item.id}
          >
            <span className="profile__label">{item.label}</span>
            <span className="profile__hint">{item.hint}</span>
          </button>
        ))}
      </div>

      <label className="slider">
        <span className="slider__label">
          Intensidade da voz e do ruído
          <output>
            {Math.round(session.volumePercent)}% <em>máx. {session.ceilingPercent}%</em>
          </output>
        </span>
        <input
          type="range"
          min={0}
          max={session.ceilingPercent}
          step={1}
          value={session.volumePercent}
          onChange={(event) => session.setVolume(Number(event.target.value))}
        />
      </label>

      <div className="row">
        <button
          type="button"
          className={`btn ${session.running ? "btn--ghost" : "btn--primary"}`}
          onClick={() => void session.toggle()}
        >
          {session.running ? "Parar" : "Começar"}
        </button>
        <button type="button" className="btn btn--ghost" onClick={session.testDuck} disabled={!session.running}>
          Testar ducking
        </button>
        <button type="button" className="btn btn--danger" onClick={session.panic}>
          Silêncio imediato
        </button>
      </div>

      <p className={`note ${session.ducked ? "note--on" : ""}`}>
        {session.ducked
          ? "Ducking ativo — o ruído desceu para ser possível ouvir a voz."
          : "Ducking: o ruído baixa automaticamente quando a voz começa (Fase 3)."}
      </p>

      {session.error && <p className="note note--error">{session.error}</p>}
    </section>
  );
}
