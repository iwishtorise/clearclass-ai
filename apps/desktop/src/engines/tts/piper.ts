import type { SpeakOptions, TtsVoice } from "./index";
import { POLICY } from "../../generated/policy";
import { bridgeUrl } from "../asr/local";

export class LocalTts {
  private active: AbortController | null = null;
  private readonly base = new URL(bridgeUrl().replace(/^ws/, "http"));

  private async request(path: string, init?: RequestInit): Promise<Response> {
    const response = await fetch(new URL(path, this.base), init);
    if (!response.ok) {
      const details = await response.json().catch(() => null);
      throw new Error(details?.message ?? `A ponte de voz respondeu com HTTP ${response.status}.`);
    }
    return response;
  }

  async voices(): Promise<TtsVoice[]> {
    const response = await this.request("/tts/voices", { signal: AbortSignal.timeout(5000) });
    return response.json();
  }

  async speak(
    text: string,
    output: { ctx: AudioContext; node: AudioNode },
    options: SpeakOptions,
    onPlayback: (duration: number, latency: number, state: AudioContextState, voiceRms: number) => void
  ): Promise<void> {
    const { ctx, node } = output;
    if (ctx.state !== "running") throw new Error(`AudioContext: ${ctx.state}. Volta a ativar a voz.`);
    const controller = new AbortController();
    this.active = controller;
    const { signal } = controller;
    const timer = window.setTimeout(() => controller.abort(new Error("Tempo limite da síntese excedido.")), 45_000);
    const start = performance.now();
    try {
      const response = await this.request("/tts/speak", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ text, voiceId: options.voiceId, rate: options.rate }),
        signal,
      });
      const buffer = await ctx.decodeAudioData(await response.arrayBuffer());
      signal.throwIfAborted();
      let peak = 0;
      let energy = 0;
      for (let channel = 0; channel < buffer.numberOfChannels; channel++) {
        for (const sample of buffer.getChannelData(channel)) {
          peak = Math.max(peak, Math.abs(sample));
          energy += sample * sample;
        }
      }
      if (peak < 0.001) throw new Error("O WAV da voz contém silêncio.");
      const gain = Math.min(4, 0.95 / peak);
      const voiceRms = gain * Math.sqrt(energy / (buffer.length * buffer.numberOfChannels));
      window.clearTimeout(timer);
      const source = ctx.createBufferSource();
      source.buffer = buffer;
      const normalize = ctx.createGain();
      normalize.gain.value = gain;
      source.connect(normalize);
      normalize.connect(node);
      try {
        await new Promise<void>((resolve, reject) => {
          const cleanup = () => {
            source.onended = null;
            signal.removeEventListener("abort", abort);
            ctx.removeEventListener("statechange", stateChanged);
          };
          const abort = () => {
            cleanup();
            source.stop();
            reject(signal.reason);
          };
          const stateChanged = () => {
            if (ctx.state === "running") return;
            cleanup();
            source.stop();
            reject(new Error(`Reprodução interrompida. AudioContext: ${ctx.state}.`));
          };
          if (ctx.state !== "running") {
            reject(new Error(`AudioContext: ${ctx.state}.`));
            return;
          }
          source.start(ctx.currentTime + POLICY.duckAttackMs / 1000);
          signal.addEventListener("abort", abort, { once: true });
          ctx.addEventListener("statechange", stateChanged);
          source.onended = () => {
            cleanup();
            resolve();
          };
          onPlayback(buffer.duration, Math.round(performance.now() - start), ctx.state, voiceRms);
        });
      } finally {
        source.disconnect();
        normalize.disconnect();
      }
    } finally {
      window.clearTimeout(timer);
      this.active = null;
    }
  }

  cancel(): void {
    this.active?.abort();
  }
}
