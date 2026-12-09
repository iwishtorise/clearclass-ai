import type { NoiseProfile } from "@shared/types";
import { POLICY } from "../generated/policy";
import { noiseBuffer } from "./noise";

interface Graph {
  ctx: AudioContext;
  filter: BiquadFilterNode;
  userGain: GainNode;
  duckGain: GainNode;
  master: GainNode;
  analyser: AnalyserNode;
  voice: GainNode;
}

/**
 * Cadeia de áudio:
 * fonte -> filtro -> userGain(<= teto) -> duckGain -> master(fade/mute) -> limiter -> analyser -> saída
 * O teto de volume e a profundidade do ducking vêm da política gerada.
 */
export class ClearClassMixer {
  private graph: Graph | null = null;
  private source: AudioBufferSourceNode | null = null;
  private profileValue: NoiseProfile = "pink";
  private volumeValue = POLICY.defaultVolumePercent;
  private duckedValue = false;
  private duckLevel = 1;
  private runningValue = false;

  get isRunning(): boolean {
    return this.runningValue;
  }

  get isDucked(): boolean {
    return this.duckedValue;
  }

  get volumePercent(): number {
    return this.volumeValue;
  }

  get profile(): NoiseProfile {
    return this.profileValue;
  }

  get outAnalyser(): AnalyserNode | null {
    return this.graph?.analyser ?? null;
  }

  get audioContext(): AudioContext | null {
    return this.graph?.ctx ?? null;
  }

  async prepareVoice(): Promise<{ ctx: AudioContext; node: AudioNode }> {
    const graph = this.ensureGraph();
    await graph.ctx.resume();
    return { ctx: graph.ctx, node: graph.voice };
  }

  async start(): Promise<void> {
    const graph = this.ensureGraph();
    await graph.ctx.resume();
    if (!this.source) this.attachSource(graph);
    this.runningValue = true;
    this.ramp(graph.master.gain, 1, POLICY.fadeInMs);
  }

  stop(): void {
    const graph = this.graph;
    this.runningValue = false;
    if (!graph) return;
    this.ramp(graph.master.gain, 0, POLICY.fadeOutMs);
    window.setTimeout(() => {
      if (!this.runningValue) this.detachSource();
    }, POLICY.fadeOutMs + 60);
  }

  /** Silêncio imediato: rampa curta (sem click) e paragem. */
  panic(): void {
    const graph = this.graph;
    this.runningValue = false;
    this.duckedValue = false;
    this.duckLevel = 1;
    if (!graph) return;
    this.ramp(graph.duckGain.gain, 1, POLICY.silenceRampMs);
    this.ramp(graph.master.gain, 0, POLICY.silenceRampMs);
    window.setTimeout(() => this.detachSource(), POLICY.silenceRampMs + 40);
  }

  setVolume(percent: number): void {
    this.volumeValue = Math.min(Math.max(percent, 0), POLICY.volumeCeilingPercent);
    const graph = this.graph;
    if (!graph) return;
    this.ramp(graph.userGain.gain, this.volumeValue / 100, 100);
    this.ramp(graph.voice.gain, this.volumeValue / 100, 100);
  }

  duck(on: boolean, voiceRms?: number): void {
    this.duckedValue = on;
    const depth = POLICY.duckDepthPercent / 100;
    // O ruído branco tem RMS próximo de 1/√3 antes do controlo de volume.
    // Mantém a voz cerca de 6 dB acima do mascaramento durante a frase.
    const voiceDepth = voiceRms === undefined ? depth : voiceRms * Math.sqrt(3) / 2;
    this.duckLevel = on ? Math.min(depth, voiceDepth) : 1;
    const graph = this.graph;
    if (!graph) return;
    this.ramp(
      graph.duckGain.gain,
      this.duckLevel,
      on ? POLICY.duckAttackMs : POLICY.duckReleaseMs
    );
  }

  setProfile(next: NoiseProfile): void {
    if (next === this.profileValue) return;
    this.profileValue = next;
    const graph = this.graph;
    if (!graph || !this.runningValue) return;

    // Troca sem click: fade curto, novo buffer, regresso suave.
    this.ramp(graph.master.gain, 0, 120);
    window.setTimeout(() => {
      const g = this.graph;
      if (!g || !this.runningValue || this.profileValue !== next) return;
      this.attachSource(g);
      this.ramp(g.master.gain, 1, 260);
    }, 140);
  }

  async setOutputDevice(deviceId: string): Promise<void> {
    const ctx = this.ensureGraph().ctx as AudioContext & { setSinkId?: (id: string) => Promise<void> };
    if (typeof ctx.setSinkId === "function") await ctx.setSinkId(deviceId === "default" ? "" : deviceId);
    else if (deviceId && deviceId !== "default") throw new Error("Saída não selecionável.");
  }

  private ensureGraph(): Graph {
    if (this.graph) return this.graph;

    const ctx = new AudioContext({ latencyHint: "interactive" });
    const limiter = ctx.createDynamicsCompressor();
    limiter.threshold.value = POLICY.limiter.thresholdDb;
    limiter.knee.value = POLICY.limiter.kneeDb;
    limiter.ratio.value = POLICY.limiter.ratio;
    limiter.attack.value = POLICY.limiter.attackMs / 1000;
    limiter.release.value = POLICY.limiter.releaseMs / 1000;

    const master = ctx.createGain();
    master.gain.value = 0;
    const duckGain = ctx.createGain();
    duckGain.gain.value = this.duckLevel;
    const userGain = ctx.createGain();
    userGain.gain.value = this.volumeValue / 100;
    const filter = ctx.createBiquadFilter();
    filter.type = "lowpass";
    filter.frequency.value = 20000;
    filter.Q.value = 0.7;
    const analyser = ctx.createAnalyser();
    analyser.fftSize = 2048;
    analyser.smoothingTimeConstant = 0.7;

    filter.connect(userGain);
    userGain.connect(duckGain);
    duckGain.connect(master);
    master.connect(limiter);
    const voice = ctx.createGain();
    voice.gain.value = this.volumeValue / 100;
    voice.connect(limiter);
    limiter.connect(analyser);
    analyser.connect(ctx.destination);

    this.graph = { ctx, filter, userGain, duckGain, master, analyser, voice };
    this.applyProfileFilter(this.graph);
    return this.graph;
  }

  private attachSource(graph: Graph): void {
    const next = graph.ctx.createBufferSource();
    next.buffer = noiseBuffer(graph.ctx, this.profileValue);
    next.loop = true;
    next.connect(graph.filter);
    next.start();

    const previous = this.source;
    this.source = next;
    if (previous) {
      try {
        previous.stop();
      } catch {
        /* já parado */
      }
      previous.disconnect();
    }
    this.applyProfileFilter(graph);
  }

  private detachSource(): void {
    const current = this.source;
    this.source = null;
    if (!current) return;
    try {
      current.stop();
    } catch {
      /* já parado */
    }
    current.disconnect();
  }

  private applyProfileFilter(graph: Graph): void {
    const cutoff = this.profileValue === "ambient" ? 900 : 20000;
    this.ramp(graph.filter.frequency, cutoff, 220);
  }

  private ramp(param: AudioParam, target: number, ms: number): void {
    const ctx = this.graph?.ctx;
    if (!ctx) {
      param.value = target;
      return;
    }
    const now = ctx.currentTime;
    param.cancelScheduledValues(now);
    param.setValueAtTime(param.value, now);
    param.linearRampToValueAtTime(target, now + ms / 1000);
  }
}
