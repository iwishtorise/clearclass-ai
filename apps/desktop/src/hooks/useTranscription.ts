import { useCallback, useMemo, useRef, useState } from "react";
import type { TranscriptSegment } from "@shared/types";
import type { AsrProvider, AsrStatus, SignalSample } from "../engines/asr";
import { DemoAsrProvider } from "../engines/asr/demo";
import { LocalAsrProvider, type AsrSource } from "../engines/asr/local";

export interface ProviderInfo {
  id: string;
  label: string;
  runsLocally: boolean;
  usesMicrophone: boolean;
  description: string;
}

export interface TranscriptionSession {
  status: AsrStatus;
  providerId: string;
  providers: ProviderInfo[];
  activeProvider: ProviderInfo | null;
  partial: TranscriptSegment | null;
  segments: TranscriptSegment[];
  latencyMs: number | null;
  error: string | null;
  signal: SignalSample | null;
  profile: string;
  setProfile: (profile: string) => void;
  start: (providerId: string, source?: AsrSource) => Promise<void>;
  selectProvider: (providerId: string) => void;
  stop: () => void;
  clear: () => void;
}

const MAX_SEGMENTS = 60;

export function useTranscription(): TranscriptionSession {
  const [status, setStatus] = useState<AsrStatus>("idle");
  // Por omissão o motor que ouve o microfone: a demonstração não transcreve voz.
  const [providerId, setProviderId] = useState("local");
  const [partial, setPartial] = useState<TranscriptSegment | null>(null);
  const [segments, setSegments] = useState<TranscriptSegment[]>([]);
  const [latencyMs, setLatencyMs] = useState<number | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [signal, setSignal] = useState<SignalSample | null>(null);
  const [profile, setProfileState] = useState("gain");
  const providerRef = useRef<AsrProvider | null>(null);

  const providers = useMemo<ProviderInfo[]>(() => {
    const local = new LocalAsrProvider();
    const demo = new DemoAsrProvider();
    return [
      {
        id: local.id,
        label: local.label,
        runsLocally: local.runsLocally,
        usesMicrophone: local.usesMicrophone,
        description: local.description,
      },
      {
        id: demo.id,
        label: demo.label,
        runsLocally: demo.runsLocally,
        usesMicrophone: demo.usesMicrophone,
        description: demo.description,
      },
    ];
  }, []);

  const stop = useCallback(() => {
    providerRef.current?.stop();
    providerRef.current = null;
    setPartial(null);
    setStatus("idle");
    setError(null);
  }, []);

  const setProfile = useCallback((next: string) => {
    setProfileState(next);
  }, []);

  const selectProvider = useCallback((nextId: string) => {
    providerRef.current?.stop();
    providerRef.current = null;
    setProviderId(nextId);
    setPartial(null);
    setStatus("idle");
    setError(null);
    setSignal(null);
  }, []);

  const start = useCallback(
    async (nextId: string, source: AsrSource = "mic") => {
      providerRef.current?.stop();
      providerRef.current = null;
      // Uma sessão nova nunca herda texto ou métricas da tentativa anterior.
      setSegments([]);
      setLatencyMs(null);
      setSignal(null);
      setError(null);
      setPartial(null);
      setProviderId(nextId);

      const provider = nextId === "local" ? new LocalAsrProvider(profile, source) : new DemoAsrProvider();
      providerRef.current = provider;

      await provider.start({
        onStatus: (next) => setStatus(next),
        onError: (message) => setError(message),
        onSignal: (sample) => setSignal(sample),
        onPartial: (segment) => setPartial(segment),
        onFinal: (segment) => {
          setPartial(null);
          setLatencyMs(Math.max(0, Math.round(performance.now() - segment.endedAtMs)));
          setSegments((previous) => [segment, ...previous].slice(0, MAX_SEGMENTS));
        },
      });
    },
    [profile]
  );

  const clear = useCallback(() => {
    setSegments([]);
    setPartial(null);
    setLatencyMs(null);
    setError(null);
  }, []);

  return {
    status,
    providerId,
    providers,
    activeProvider: providers.find((item) => item.id === providerId) ?? null,
    partial,
    segments,
    latencyMs,
    error,
    signal,
    profile,
    setProfile,
    start,
    selectProvider,
    stop,
    clear,
  };
}
