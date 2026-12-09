export type VadEvent = "speech-start" | "speech-end" | null;

export interface VadOptions {
  /** Nível (0..1) acima do qual há fala. */
  threshold: number;
  /** Quanto tempo de silêncio fecha o segmento. */
  hangoverMs: number;
  /** Duração mínima para o segmento contar como fala. */
  minSpeechMs: number;
}

const DEFAULTS: VadOptions = { threshold: 0.12, hangoverMs: 450, minSpeechMs: 220 };

/**
 * VAD por energia, independente da plataforma: recebe níveis 0..1 e devolve
 * transições. O mesmo desenho está replicado no iOS (Speech + AVAudioEngine).
 */
export class EnergyVad {
  private readonly options: VadOptions;
  private speaking = false;
  private lastLoudAt = 0;
  private startedAt = 0;

  constructor(options: Partial<VadOptions> = {}) {
    this.options = { ...DEFAULTS, ...options };
  }

  get isSpeaking(): boolean {
    return this.speaking;
  }

  push(level: number, atMs: number): VadEvent {
    if (level >= this.options.threshold) {
      this.lastLoudAt = atMs;
      if (!this.speaking) {
        this.speaking = true;
        this.startedAt = atMs;
        return "speech-start";
      }
      return null;
    }

    if (this.speaking && atMs - this.lastLoudAt >= this.options.hangoverMs) {
      const duration = this.lastLoudAt - this.startedAt;
      this.speaking = false;
      return duration >= this.options.minSpeechMs ? "speech-end" : null;
    }

    return null;
  }

  reset(): void {
    this.speaking = false;
    this.lastLoudAt = 0;
    this.startedAt = 0;
  }
}
