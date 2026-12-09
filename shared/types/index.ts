/**
 * Contratos partilhados entre o desktop (Tauri/React) e o iOS (SwiftUI).
 * Fonte de verdade do que atravessa camadas; o equivalente Swift vive em
 * apps/ios/ClearClassCore e a política em shared/policy.json.
 */

export type NoiseProfile = "white" | "pink" | "brown" | "ambient";

export type SessionStatus = "idle" | "running" | "suspended" | "error";

export interface VolumePolicy {
  version: number;
  /** Teto absoluto do volume master, em percentagem. Nunca ultrapassar. */
  volumeCeilingPercent: number;
  defaultVolumePercent: number;
  /** Profundidade do ducking: ruído desce para esta % do volume do utilizador. */
  duckDepthPercent: number;
  duckAttackMs: number;
  duckReleaseMs: number;
  fadeInMs: number;
  fadeOutMs: number;
  silenceRampMs: number;
  sessionReminderMinutes: number;
  limiter: {
    thresholdDb: number;
    kneeDb: number;
    ratio: number;
    attackMs: number;
    releaseMs: number;
  };
}

export type AudioDeviceKind = "input" | "output";

export interface AudioDeviceInfo {
  id: string;
  label: string;
  kind: AudioDeviceKind;
  isDefault: boolean;
}

/** Segmento de transcrição. `isFinal === false` é texto provisório (partial). */
export interface TranscriptSegment {
  id: string;
  text: string;
  /** 0..1 — confiança do motor ASR. Nunca inventar: abaixo do limiar, descartar. */
  confidence: number;
  startedAtMs: number;
  endedAtMs: number;
  isFinal: boolean;
}

export interface PlatformInfo {
  os: "macos" | "ios" | "web";
  arch: string;
  appVersion: string;
}
