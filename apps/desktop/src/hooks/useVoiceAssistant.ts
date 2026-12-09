import { useCallback, useEffect, useRef, useState } from "react";
import type { TranscriptSegment } from "@shared/types";
import { LocalTts, type TtsVoice } from "../engines/tts";
import { SpeechQueue } from "../engines/tts/queue";

type PrepareVoice = () => Promise<{ ctx: AudioContext; node: AudioNode }>;
const voiceTest = "Olá. Este é um teste de voz em português de Portugal.";

export type VoiceAssistant = ReturnType<typeof useVoiceAssistant>;

export function useVoiceAssistant(
  segments: TranscriptSegment[],
  onDucking: (on: boolean, voiceRms?: number) => void,
  prepareVoice: PrepareVoice,
  autoSpeechAllowed: boolean
) {
  const [tts] = useState(() => new LocalTts());
  // Preserve every final. Backlog is reported instead of silently dropping speech.
  const queue = useRef(new SpeechQueue());
  const busy = useRef(false);
  const seen = useRef(new WeakSet<TranscriptSegment>());
  const output = useRef<Awaited<ReturnType<PrepareVoice>> | null>(null);
  const voice = useRef("");
  const speed = useRef(1.15);
  const replayId = useRef(0);
  const [voices, setVoices] = useState<TtsVoice[]>([]);
  const [voiceId, setVoiceIdState] = useState("");
  const [rate, setRateState] = useState(1.15);
  const [enabled, setEnabledState] = useState(false);
  const [phase, setPhase] = useState("Pronto");
  const [pending, setPending] = useState(0);
  const [spokenCount, setSpokenCount] = useState(0);
  const [lastText, setLastText] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [diagnostic, setDiagnostic] = useState<{ duration: number; latency: number; state: AudioContextState } | null>(null);
  const enabledRequest = useRef(0);
  const allowed = useRef(autoSpeechAllowed);
  allowed.current = autoSpeechAllowed;

  const loadVoices = useCallback(async () => {
    const list = await tts.voices();
    setVoices(list);
    if (!list.some(({ id }) => id === voice.current)) {
      voice.current = list[0]?.id ?? "";
      setVoiceIdState(voice.current);
    }
    if (!voice.current) throw new Error("Sem vozes PT-PT disponíveis.");
  }, [tts]);

  useEffect(() => {
    void loadVoices().catch(() => setError("Síntese local indisponível. Confirma se a ponte local está atualizada e a correr."));
  }, [loadVoices]);

  const drain = useCallback(async () => {
    if (busy.current || !output.current) return;
    busy.current = true;
    try {
      for (let next = queue.current.dequeue(); next !== null; next = queue.current.dequeue()) {
        setPending(queue.current.size);
        setLastText(next);
        setError(null);
        setPhase("A sintetizar");
        let ducked = false;
        try {
          await tts.speak(next, output.current, { voiceId: voice.current, rate: speed.current },
            (duration, latency, state, voiceRms) => {
              ducked = true;
              onDucking(true, voiceRms);
              setPhase("A falar");
              setDiagnostic({ duration, latency, state });
              console.info("[tts] reprodução iniciada", { duration, latency, state, voiceRms, queuePending: queue.current.size, rate: speed.current });
            });
          setSpokenCount((count) => count + 1);
          console.info("[tts] reprodução terminada");
        } catch (cause) {
          if (!(cause instanceof DOMException && cause.name === "AbortError")) {
            console.error("[tts] falha", cause);
            setError(cause instanceof Error ? cause.message : "Falha na síntese de voz.");
          }
        } finally {
          if (ducked) onDucking(false);
          setPhase("Pronto");
        }
      }
    } finally {
      busy.current = false;
    }
  }, [onDucking, tts]);

  useEffect(() => {
    if (!enabled || !autoSpeechAllowed) return;
    for (const segment of [...segments].reverse()) {
      if (seen.current.has(segment)) continue;
      seen.current.add(segment);
      queue.current.enqueue(segment.id, segment.text);
      console.info("[tts] final em fila", { id: segment.id, pending: queue.current.size, dropped: queue.current.droppedCount });
    }
    setPending(queue.current.size);
    void drain();
  }, [segments, enabled, autoSpeechAllowed, drain]);

  const stop = useCallback(() => {
    enabledRequest.current++;
    queue.current.clear();
    setPending(0);
    tts.cancel();
    onDucking(false);
  }, [onDucking, tts]);

  const prepare = async () => {
    // Invocado diretamente pelo gesto do utilizador, antes dos pedidos à ponte.
    const ready = await prepareVoice();
    if (!voice.current) await loadVoices();
    output.current = ready;
  };

  const setEnabled = async (on: boolean) => {
    if (!on) {
      setEnabledState(false);
      stop();
      return;
    }
    const request = ++enabledRequest.current;
    setError(null);
    try {
      await prepare();
      if (request !== enabledRequest.current) return;
      for (const segment of segments) seen.current.add(segment);
      setEnabledState(true);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Não foi possível iniciar a voz.");
    }
  };

  const replay = async (text: string) => {
    const request = enabledRequest.current;
    setError(null);
    try {
      await prepare();
      if (request !== enabledRequest.current) return;
      if (!queue.current.enqueue(`replay-${++replayId.current}`, text)) return;
      setPending(queue.current.size);
      void drain();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Não foi possível iniciar a voz.");
    }
  };

  useEffect(() => {
    if (autoSpeechAllowed) return;
    setEnabledState(false);
    stop();
  }, [autoSpeechAllowed, stop]);

  return {
    enabled, phase, voices, voiceId, rate, spokenCount, lastText, error, pending, diagnostic,
    setEnabled, replay, stop,
    test: () => replay(voiceTest),
    setVoiceId(id: string) {
      voice.current = id;
      setVoiceIdState(id);
    },
    setRate(value: number) {
      speed.current = Math.min(2, Math.max(0.8, value));
      setRateState(speed.current);
    },
  };
}
