import { useEffect, useRef, useState } from "react";
import type { TranscriptSegment } from "@shared/types";
import type { TranscriptionSession } from "../hooks/useTranscription";
import type { AudioSession } from "../hooks/useAudioSession";
import { wordErrorRate } from "../engines/wer";
import { LocalTts } from "../engines/tts";
import { bridgeUrl } from "../engines/asr/local";
import { Icon } from "./Icon";
const reference = "Bom dia. Hoje vamos estudar as bases de dados relacionais. A chave primária identifica cada registo de forma única. Na próxima aula vamos escrever consultas.";
type Result = { text: string; directory: string; segments: { inferenceMs: number }[] };
interface Props { session: TranscriptionSession; audio: AudioSession; segments: TranscriptSegment[]; }
export function PhysicalBenchmarkCard({ session, audio }: Props) {
  const [phase, setPhase] = useState("Sem sinal"), [error, setError] = useState("");
  const [distance, setDistance] = useState("30cm"), [db, setDb] = useState(-120);
  const [count, setCount] = useState<number | null>(null), [seconds, setSeconds] = useState(0);
  const [result, setResult] = useState<Result | null>(null), [auto, setAuto] = useState(true);
  const [url, setUrl] = useState(""), [check, setCheck] = useState("");
  const stream = useRef<MediaStream | null>(null), ctx = useRef<AudioContext | null>(null);
  const recorder = useRef<MediaRecorder | null>(null), level = useRef(-120);
  const tts = useRef(new LocalTts());
  const active = phase === "A gravar" || phase === "A processar" || count !== null;
  useEffect(() => () => { stream.current?.getTracks().forEach(t => t.stop()); void ctx.current?.close(); }, []);
  useEffect(() => {
    if (phase !== "A gravar") return;
    const start = Date.now(), timer = window.setInterval(() => setSeconds((Date.now() - start) / 1000), 100);
    return () => clearInterval(timer);
  }, [phase]);
  async function connect() {
    setError(""); setPhase("A pedir permissão"); session.stop();
    try {
      stream.current?.getTracks().forEach(t => t.stop()); await ctx.current?.close();
      const devices = await navigator.mediaDevices.enumerateDevices();
      const mac = devices.find(d => d.kind === "audioinput" && /MacBook.*Microphone/i.test(d.label));
      const s = await navigator.mediaDevices.getUserMedia({ audio: { ...(mac ? { deviceId: { exact: mac.deviceId } } : {}), echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
      stream.current = s;
      const c = new AudioContext(); ctx.current = c; await c.resume();
      const a = c.createAnalyser(); a.fftSize = 2048; c.createMediaStreamSource(s).connect(a);
      const samples = new Float32Array(a.fftSize);
      function tick() {
        if (ctx.current !== c || c.state === "closed") return;
        a.getFloatTimeDomainData(samples);
        let energy = 0; for (const v of samples) energy += v * v;
        level.current = 20 * Math.log10(Math.max(1e-6, Math.sqrt(energy / samples.length)));
        setDb(level.current); window.setTimeout(tick, 80);
      }
      tick(); setPhase("Microfone ativo");
    } catch (e) { setPhase(e instanceof DOMException && e.name === "NotAllowedError" ? "Sem permissão" : "Erro"); setError(String(e)); }
  }
  async function speak(text: string) {
    try { const output = await audio.prepareVoice(); await tts.current.speak(text, output, { voiceId: "pt-PT-joana", rate: 1.15 }, () => {}); }
    catch (e) { setError(String(e)); }
  }
  async function begin() {
    if (!stream.current) {
      // O botão principal deve ser utilizável sem obrigar o utilizador a
      // descobrir primeiro o painel de preparação. A permissão continua a
      // ser pedida pelo mesmo caminho getUserMedia/MediaRecorder.
      await connect();
      if (!stream.current) return;
    }
    setResult(null); setError(""); setSeconds(0);
    for (let n = 3; n > 0; n--) { setCount(n); await new Promise(resolve => setTimeout(resolve, 1000)); }
    setCount(null);
    const chunks: BlobPart[] = [];
    let rec: MediaRecorder;
    try {
      rec = new MediaRecorder(stream.current);
    } catch (cause) {
      setCount(null);
      setError(`Não foi possível iniciar a gravação: ${String(cause)}`);
      return;
    }
    recorder.current = rec;
    rec.ondataavailable = e => { if (e.data.size) chunks.push(e.data); };
    rec.onstop = () => {
      const blob = new Blob(chunks, { type: rec.mimeType });
      setUrl(old => { if (old) URL.revokeObjectURL(old); return URL.createObjectURL(blob); });
      setPhase("A processar");
      void (async () => {
        try {
          const response = await fetch(bridgeUrl().replace(/^ws/, "http") + "/physical-test?distance=" + distance, { method: "POST", body: blob, signal: AbortSignal.timeout(240000) });
          const data = await response.json(); if (!response.ok) throw new Error(data.message);
          setResult(data); setPhase("Concluído"); if (auto && data.text) await speak(data.text);
        } catch (e) { setError(String(e)); setPhase("Erro"); }
      })();
    };
    rec.start(250); setPhase("A gravar");
  }
  const signal = !!stream.current && db > -85, wer = result ? wordErrorRate(reference, result.text) : null;
  return <section className="glass card physical-benchmark">
    <div className="benchmark-heading"><div className="panel-title"><span className="panel-icon"><Icon name="test" /></span><div><h2>Teste físico ASR</h2><p>Avalia a transcrição em condições reais e de distância.</p></div></div><details className="reference-phrase"><summary><Icon name="file" />Referência da frase</summary><p>{reference}</p></details></div>
    <details className="benchmark-tools"><summary>Preparar e testar microfone</summary>
    <div className="row"><button className="btn btn--primary" disabled={active} onClick={() => void connect()}>MacBook — ligar microfone</button><button className="btn btn--ghost" disabled={active} onClick={() => setError("A ligação iPhone ainda não está integrada neste cartão. Esta ronda usa o MacBook.")}>iPhone Wi-Fi</button></div>
    <p role="status">{phase === "Sem permissão" ? "MICROFONE SEM PERMISSÃO — permite o acesso nas definições deste site." : phase === "Microfone ativo" ? signal ? "● Microfone ativo" : "● Sem áudio" : phase}</p>
    <meter aria-label="Nível do microfone em tempo real" min={-85} max={0} value={db} style={{ width: "100%", height: 40 }} />
    <p>Entrada: {db.toFixed(1)} dBFS</p>
    <div className="row"><button className="btn btn--ghost" disabled={!stream.current || active} onClick={() => { setCheck("Fala durante 3 segundos…"); let heard = false; const timer = setInterval(() => { heard ||= level.current > -65; }, 80); setTimeout(() => { clearInterval(timer); setCheck(heard ? "✓ Estou a receber áudio — confirma que acompanha a tua voz." : "✕ Não estou a receber áudio"); }, 3000); }}>Testar microfone</button><button className="btn btn--ghost" disabled={active} onClick={() => void speak("Teste de áudio. Se estás a ouvir esta frase, a saída de voz está a funcionar.")}>Testar Joana</button></div>
    {check && <p role="status">{check}</p>}
    </details>
    <div className="distance-picker"><p>Onde estás?</p><div className="row">{([{id:"30cm", label:"30 cm", icon:"target"}, {id:"1.5m", label:"1,5 m", icon:"person"}, {id:"3m", label:"3 m", icon:"wifi"}] as const).map(item => <button key={item.id} className={`btn ${distance === item.id ? "btn--primary" : "btn--ghost"}`} aria-pressed={distance === item.id} disabled={active} onClick={() => setDistance(item.id)}><Icon name={item.icon} />{item.label}</button>)}</div></div>
    {count !== null && <h2 aria-live="assertive">{count}</h2>}
    {phase === "A gravar" && <><h2>FALA AGORA</h2><p>● GRAVANDO — {Math.floor(seconds / 60).toString().padStart(2, "0")}:{Math.floor(seconds % 60).toString().padStart(2, "0")}</p></>}
    {(count !== null || phase === "A gravar") && <p>{reference}</p>}
    <button className="btn btn--primary benchmark-start" disabled={active} onClick={() => void begin()}><Icon name="play" />Começar teste</button>
    {!stream.current && !active && <p className="note">Ao começar, o MacBook pedirá acesso ao microfone se ainda não estiver autorizado.</p>}
    {phase === "A gravar" && <button className="btn btn--danger" onClick={() => recorder.current?.stop()}>TERMINAR TESTE</button>}
    <label className="benchmark-autoread"><input type="checkbox" checked={auto} onChange={e => setAuto(e.target.checked)} /> Ler automaticamente quando terminar</label>
    {url && <><p>Gravação original</p><audio controls src={url} /></>}
    {result && <><h3>O que disseste</h3><p>{result.text || "Não foi reconhecida fala."}</p><p>WER: {(wer!.wer * 100).toFixed(1)}% — pode exceder 100% quando há muitas inserções.</p><p>Palavras corretas: {wer!.correct}/{wer!.words} ({(100 * wer!.correct / Math.max(1, wer!.words)).toFixed(1)}% da referência).</p><p>Substituições (S): {wer!.substitutions} · Omissões (D): {wer!.deletions} · Inserções (I): {wer!.insertions}</p><p>Tempo de inferência: {(result.segments.reduce((sum, s) => sum + s.inferenceMs, 0) / 1000).toFixed(1)} s</p><button className="btn btn--primary" disabled={!result.text} onClick={() => void speak(result.text)}>Ouvir transcrição</button><details><summary>Mostrar diagnóstico técnico</summary><pre style={{ whiteSpace: "pre-wrap", overflowWrap: "anywhere" }}>{JSON.stringify({ wer, ...result }, null, 2)}</pre></details></>}
    {error && <p role="alert" className="note--error">{error}</p>}
  </section>;
}
