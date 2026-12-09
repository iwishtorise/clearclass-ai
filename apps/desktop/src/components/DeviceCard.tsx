import type { AudioSession } from "../hooks/useAudioSession";
import type { PhoneLink } from "../hooks/usePhoneLink";
import { Meter } from "./Meter";
import { Icon } from "./Icon";

interface Props {
  session: AudioSession;
  phone: PhoneLink;
  onStopCapture: () => void;
}

export function DeviceCard({ session, phone, onStopCapture }: Props) {
  const usingPhone = phone.source === "iphone";
  const inputLevel = usingPhone ? phone.level : session.micLevel;
  const capturing = session.micOn || (usingPhone && phone.connected);

  return (
    <section className="glass card device-card">
      <div className="card__head">
        <div className="panel-title">
          <span className="panel-icon"><Icon name="mic" /></span>
          <p className="eyebrow">Camada 2 · Entrada</p>
          <h2>Microfone e saída</h2>
        </div>
        <button type="button" className="btn btn--tiny btn--ghost" onClick={() => void session.refreshDevices()}>
          <Icon name="refresh" />Atualizar
        </button>
      </div>

      <div className="row source-picker">
        <button
          type="button"
          className={`btn ${usingPhone ? "btn--ghost" : "btn--primary"}`}
          onClick={() => phone.selectSource("mac")}
          aria-pressed={!usingPhone}
        >
          <Icon name="laptop" />Microfone do Mac
        </button>
        <button
          type="button"
          className={`btn ${usingPhone ? "btn--primary" : "btn--ghost"}`}
          onClick={() => phone.selectSource("iphone")}
          aria-pressed={usingPhone}
        >
          <Icon name="phone" />iPhone 13 Pro (Wi-Fi)
        </button>
      </div>

      <p className={`note ${capturing ? "note--on" : ""}`}>
        {capturing ? (
          <>
            <span className="mic-dot" aria-hidden="true" /> Microfone ativo — {usingPhone ? "iPhone via Wi-Fi" : "Mac"}
          </>
        ) : (
          "Microfone desligado."
        )}
      </p>

      {usingPhone && (
        <div className="pair">
          <div className="pair__head">
            <span className={`chip ${phone.connected ? "chip--on" : ""}`}>
              {phone.connected ? "iPhone ligado" : phone.serving ? "À espera do iPhone" : "Servidor parado"}
            </span>
            <span className="pair__device">{phone.device ?? "—"}</span>
          </div>

          {phone.serving ? (
            <>
              <label className="field">
                <span>Endereço no iPhone (mesma rede Wi-Fi)</span>
                <code className="pair__code">{phone.url || "—"}</code>
              </label>
              <label className="field">
                <span>Token da sessão</span>
                <code className="pair__code pair__code--token">{phone.token || "—"}</code>
              </label>
            </>
          ) : (
            <p className="note">
              Liga o servidor para o iPhone enviar áudio. O servidor só existe na rede local e exige token.
            </p>
          )}

          <div className="row">
            <button
              type="button"
              className={`btn ${phone.serving ? "btn--ghost" : "btn--primary"}`}
              onClick={() => (phone.serving ? phone.stopServer() : phone.startServer())}
              disabled={!phone.bridgeOnline}
            >
              {phone.serving ? "Parar servidor" : "Ligar servidor"}
            </button>
            <button type="button" className="btn btn--danger" onClick={onStopCapture}>
              Parar captação
            </button>
          </div>

          <div className="signal__values">
            <span>Taxa {phone.sampleRate ? `${phone.sampleRate / 1000} kHz` : "—"}</span>
            <span>RTT {phone.connected ? `${Math.round(phone.rttMs)} ms` : "—"}</span>
            <span>Buffer {phone.connected ? `${Math.round(phone.bufferMs)} ms` : "—"}</span>
            <span>Perda {phone.connected ? `${phone.lossPercent.toFixed(1)} %` : "—"}</span>
            <span>Jitter {phone.connected ? `${Math.round(phone.jitterMs)} ms` : "—"}</span>
            <span>Pacotes {phone.packets}</span>
          </div>
          {phone.connected && (
            <div className="signal__values">
              <span>RMS {phone.rmsDbfs === null ? "—" : `${phone.rmsDbfs.toFixed(1)} dBFS`}</span>
              <span>Pico {phone.peakDbfs === null ? "—" : `${phone.peakDbfs.toFixed(1)} dBFS`}</span>
              <span>SNR≈ {phone.snrDb === null ? "—" : `${Math.round(phone.snrDb)} dB`}</span>
            </div>
          )}
          {!phone.bridgeOnline && (
            <p className="note note--warn">
              A ponte local está offline. Arranca com <code>bun run asr</code> e volta a tentar.
            </p>
          )}
          {phone.error && <p className="note note--error">{phone.error}</p>}
          <p className="note">
            O áudio do iPhone entra no mesmo sidecar (Whisper + Silero VAD) e não é gravado nem enviado para fora da
            rede local.
          </p>
        </div>
      )}

      <label className="field">
        <span>Microfone do Mac</span>
        <select
          value={session.inputId}
          onChange={(event) => void session.selectInput(event.target.value)}
          disabled={usingPhone}
        >
          <option value="">Predefinido do sistema</option>
          {session.inputs.map((device) => (
            <option key={device.id} value={device.id}>
              {device.label}
            </option>
          ))}
        </select>
      </label>

      <label className="field">
        <span>Saída (fones com fio)</span>
        <select value={session.outputId} onChange={(event) => void session.selectOutput(event.target.value)}>
          <option value="">Predefinida do sistema</option>
          {session.outputs.map((device) => (
            <option key={device.id} value={device.id}>
              {device.label}
            </option>
          ))}
        </select>
      </label>

      <div className="row mic-action">
        <button
          type="button"
          className={`btn ${session.micOn ? "btn--ghost" : "btn--primary"}`}
          onClick={() => (session.micOn ? session.disableMic() : void session.enableMic())}
          disabled={usingPhone}
        >
          <Icon name="mic" />{session.micOn ? "Desligar microfone" : "Ligar microfone"}
        </button>
      </div>

      <Meter level={inputLevel} label={`Nível de entrada${usingPhone ? " (iPhone)" : ""}`} tone="input" />
      <Meter level={session.outputLevel} label="Nível de saída" tone="output" />

      {session.micError && <p className="note note--error">{session.micError}</p>}
      <p className="note">
        A captura é contínua e só em memória. Nada é gravado nem enviado para fora deste dispositivo.
      </p>
    </section>
  );
}
