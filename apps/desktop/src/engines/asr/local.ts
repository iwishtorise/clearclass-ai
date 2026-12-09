import type { AsrHandlers, AsrProvider, SignalSample } from "./index";
import type { TranscriptSegment } from "@shared/types";
import { finalizeSegment, partialSegment } from "../segmenter";
import { overlapDelta } from "../overlap";

interface BridgeEvent {
  event: string;
  text?: string;
  seq?: number;
  audioStartMs?: number;
  audioEndMs?: number;
  confidence?: number;
  message?: string;
  listening?: boolean;
  exitCode?: number;
  profile?: string;
  rmsDbfs?: number;
  peakDbfs?: number;
  snrDb?: number;
  clippedSamples?: number;
  rssMb?: number;
  cpuPercent?: number;
}

export function bridgeUrl(): string {
  const env = (import.meta as unknown as { env?: Record<string, string | undefined> }).env;
  return env?.VITE_ASR_BRIDGE ?? "ws://127.0.0.1:8790";
}

export type AsrSource = "mic" | "phone";

/**
 * Whisper.cpp + Silero VAD a correr neste Mac, através da ponte local.
 *
 * Tudo acontece na máquina: o WebSocket é 127.0.0.1 e o sidecar nativo lê o
 * microfone. Não há pedido HTTP para nenhum serviço de transcrição.
 */
export class LocalAsrProvider implements AsrProvider {
  readonly id = "local";
  readonly label = "Whisper local (no dispositivo)";
  readonly runsLocally = true;
  readonly usesMicrophone = true;
  readonly description = "whisper.cpp com Silero VAD neste Mac. O áudio não sai do dispositivo.";

  private readonly sessionId = crypto.randomUUID();
  private socket: WebSocket | null = null;
  private handlers: AsrHandlers | null = null;
  private previousFinal: TranscriptSegment | null = null;

  constructor(
    private readonly profile: string = "gain",
    private readonly source: AsrSource = "mic"
  ) {}

  async start(handlers: AsrHandlers): Promise<void> {
    this.stop();
    this.handlers = handlers;
    this.previousFinal = null;

    const socket = new WebSocket(bridgeUrl());
    this.socket = socket;

    socket.onopen = () => {
      socket.send(JSON.stringify({ cmd: "start", profile: this.profile, source: this.source }));
    };

    socket.onmessage = (event) => this.receive(String(event.data));

    socket.onerror = () => {
      if (this.socket !== socket) return;
      handlers.onError("A ponte local não responde. Arranca-a com `bun run asr` (porta 8790).");
      handlers.onStatus("error");
    };

    socket.onclose = () => {
      if (this.socket !== socket) return;
      this.socket = null;
      handlers.onError("A ligação à ponte local foi fechada.");
      handlers.onStatus("error");
    };
  }

  stop(): void {
    const socket = this.socket;
    this.socket = null;
    this.handlers = null;
    this.previousFinal = null;
    if (!socket) return;
    if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ cmd: "stop" }));
    socket.close();
  }

  private receive(raw: string): void {
    let event: BridgeEvent;
    try {
      event = JSON.parse(raw) as BridgeEvent;
    } catch {
      return;
    }
    const handlers = this.handlers;
    if (!handlers) return;

    if (event.event === "partial" && event.text) {
      handlers.onPartial(
        partialSegment({
          text: event.text,
          confidence: event.confidence ?? 0.9,
          startedAtMs: this.localClock(event.audioStartMs),
          endedAtMs: this.localClock(event.audioEndMs),
        })
      );
      return;
    }

    if (event.event === "final" && event.text) {
      const segment = this.finalSegment(event);
      console.info("[asr] Whisper final", { seq: event.seq, confidence: event.confidence, accepted: Boolean(segment) });
      if (segment) handlers.onFinal(segment);
      return;
    }

    if (event.event === "ready" || (event.event === "status" && event.listening === true)) {
      handlers.onStatus("listening");
      return;
    }

    if (event.event === "signal" && typeof event.rmsDbfs === "number") {
      const sample: SignalSample = {
        rmsDbfs: event.rmsDbfs,
        peakDbfs: event.peakDbfs ?? -120,
        snrDb: event.snrDb ?? 0,
        clippedSamples: event.clippedSamples ?? 0,
      };
      handlers.onSignal?.(sample);
      return;
    }

    if (event.event === "status" && event.listening === false) {
      if (event.exitCode) handlers.onStatus("error");
      else handlers.onStatus("idle");
      return;
    }

    if (event.event === "error") {
      handlers.onError(event.message ?? "O motor local falhou.");
      handlers.onStatus("error");
    }
  }

  private finalSegment(event: BridgeEvent): TranscriptSegment | null {
    const segment = finalizeSegment(
      {
        text: event.text ?? "",
        confidence: event.confidence ?? 0.9,
        startedAtMs: this.localClock(event.audioStartMs),
        endedAtMs: this.localClock(event.audioEndMs),
      },
      { minConfidence: 0.4 }
    );
    if (!segment) return null;
    const id = typeof event.seq === "number" ? `local-${this.sessionId}-${event.seq}` : segment.id;
    // Emite a hipótese reconciliada quando as janelas têm sobreposição temporal.
    // A UI recebe uma única frase de fronteira, nunca duas cópias concatenadas.
    const previous = this.previousFinal;
    if (previous && segment.startedAtMs < previous.endedAtMs) {
      // O texto anterior já foi entregue à UI/TTS: só emitimos o delta novo.
      const delta = overlapDelta(previous.text, segment.text);
      if (!delta) return null;
      this.previousFinal = { ...segment, text: delta, id };
      return this.previousFinal;
    }
    this.previousFinal = { ...segment, id };
    return this.previousFinal;
  }

  /** O sidecar usa relógio de parede; a app usa `performance.now()`. */
  private localClock(epochMs?: number): number {
    if (!epochMs) return performance.now();
    return performance.now() - (Date.now() - epochMs);
  }
}
