import type { TranscriptSegment } from "@shared/types";

export type AsrStatus = "idle" | "listening" | "error";

/** Nível do sinal medido no áudio cru (antes de qualquer processamento). */
export interface SignalSample {
  rmsDbfs: number;
  peakDbfs: number;
  snrDb: number;
  clippedSamples: number;
}

export interface AsrHandlers {
  onPartial: (segment: TranscriptSegment) => void;
  onFinal: (segment: TranscriptSegment) => void;
  onStatus: (status: AsrStatus) => void;
  onError: (message: string) => void;
  onSignal?: (sample: SignalSample) => void;
}

export interface AsrProvider {
  readonly id: string;
  readonly label: string;
  /** false = o áudio pode sair do dispositivo (ex.: reconhecimento do navegador). */
  readonly runsLocally: boolean;
  /** false = não abre o microfone (só simula texto). */
  readonly usesMicrophone: boolean;
  readonly description: string;
  start(handlers: AsrHandlers): Promise<void>;
  stop(): void;
}
