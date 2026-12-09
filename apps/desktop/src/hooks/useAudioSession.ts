import { useCallback, useEffect, useRef, useState } from "react";
import type { AudioDeviceInfo, NoiseProfile } from "@shared/types";
import { POLICY } from "../generated/policy";
import { ClearClassMixer } from "../audio/mixer";
import { readLevel } from "../audio/meter";

export interface AudioSession {
  profile: NoiseProfile;
  volumePercent: number;
  running: boolean;
  muted: boolean;
  ducked: boolean;
  outputLevel: number;
  micLevel: number;
  micOn: boolean;
  micError: string | null;
  error: string | null;
  inputs: AudioDeviceInfo[];
  outputs: AudioDeviceInfo[];
  inputId: string;
  outputId: string;
  ceilingPercent: number;
  toggle: () => Promise<void>;
  panic: () => void;
  setProfile: (profile: NoiseProfile) => void;
  setVolume: (percent: number) => void;
  prepareVoice: () => ReturnType<ClearClassMixer["prepareVoice"]>;
  testDuck: () => void;
  setDucked: (on: boolean, voiceRms?: number) => void;
  enableMic: () => Promise<void>;
  disableMic: () => void;
  selectInput: (id: string) => Promise<void>;
  selectOutput: (id: string) => Promise<void>;
  refreshDevices: () => Promise<void>;
}

interface MicGraph {
  stream: MediaStream;
  ctx: AudioContext;
  analyser: AnalyserNode;
}

export function useAudioSession(): AudioSession {
  const mixerRef = useRef<ClearClassMixer | null>(null);
  if (mixerRef.current === null) mixerRef.current = new ClearClassMixer();
  const micRef = useRef<MicGraph | null>(null);
  const duckTimer = useRef<number | null>(null);

  const [profile, setProfileState] = useState<NoiseProfile>("pink");
  const [volumePercent, setVolumeState] = useState(POLICY.defaultVolumePercent);
  const [running, setRunning] = useState(false);
  const [muted, setMuted] = useState(false);
  const [ducked, setDuckedState] = useState(false);
  const [outputLevel, setOutputLevel] = useState(0);
  const [micLevel, setMicLevel] = useState(0);
  const [micOn, setMicOn] = useState(false);
  const [micError, setMicError] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [inputs, setInputs] = useState<AudioDeviceInfo[]>([]);
  const [outputs, setOutputs] = useState<AudioDeviceInfo[]>([]);
  const [inputId, setInputId] = useState("");
  const [outputId, setOutputId] = useState("");

  const refreshDevices = useCallback(async () => {
    if (!navigator.mediaDevices?.enumerateDevices) return;
    try {
      const list = await navigator.mediaDevices.enumerateDevices();
      const toInfo = (kind: "input" | "output") => (device: MediaDeviceInfo, index: number): AudioDeviceInfo => ({
        id: device.deviceId,
        label: device.label || `${kind === "input" ? "Microfone" : "Saída"} ${index + 1}`,
        kind,
        isDefault: device.deviceId === "default",
      });
      setInputs(list.filter((d) => d.kind === "audioinput").map(toInfo("input")));
      setOutputs(list.filter((d) => d.kind === "audiooutput").map(toInfo("output")));
    } catch {
      /* enumerar dispositivos pode falhar sem permissão */
    }
  }, []);

  useEffect(() => {
    void refreshDevices();
    const media = navigator.mediaDevices;
    if (!media) return;
    const handler = () => void refreshDevices();
    media.addEventListener("devicechange", handler);
    return () => media.removeEventListener("devicechange", handler);
  }, [refreshDevices]);

  useEffect(() => {
    let raf = 0;
    let last = 0;
    let outBuffer: Float32Array | null = null;
    let micBuffer: Float32Array | null = null;

    const tick = (now: number) => {
      raf = requestAnimationFrame(tick);
      const out = mixerRef.current?.outAnalyser ?? null;
      const mic = micRef.current?.analyser ?? null;
      let nextOut: number | null = null;
      let nextMic: number | null = null;

      if (out) {
        if (!outBuffer || outBuffer.length !== out.fftSize) outBuffer = new Float32Array(out.fftSize);
        nextOut = readLevel(out, outBuffer);
      }
      if (mic) {
        if (!micBuffer || micBuffer.length !== mic.fftSize) micBuffer = new Float32Array(mic.fftSize);
        nextMic = readLevel(mic, micBuffer);
      }

      if (now - last >= 60) {
        last = now;
        if (nextOut !== null) setOutputLevel(nextOut);
        if (nextMic !== null) setMicLevel(nextMic);
      }
    };

    raf = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(raf);
  }, []);

  const stopMicInternal = useCallback(() => {
    const mic = micRef.current;
    micRef.current = null;
    if (!mic) return;
    mic.stream.getTracks().forEach((track) => track.stop());
    void mic.ctx.close();
  }, []);

  const startMic = useCallback(
    async (deviceId: string) => {
      setMicError(null);
      try {
        const stream = await navigator.mediaDevices.getUserMedia({
          audio: {
            ...(deviceId ? { deviceId: { exact: deviceId } } : {}),
            echoCancellation: false,
            noiseSuppression: false,
            autoGainControl: false,
          },
        });
        const ctx = new AudioContext();
        const source = ctx.createMediaStreamSource(stream);
        const analyser = ctx.createAnalyser();
        analyser.fftSize = 2048;
        analyser.smoothingTimeConstant = 0.6;
        source.connect(analyser); // nunca ligado à saída: evita realimentação
        stopMicInternal();
        micRef.current = { stream, ctx, analyser };
        setMicOn(true);
        await refreshDevices();
      } catch {
        setMicError("Microfone indisponível. Autoriza o acesso ao microfone nas definições.");
      }
    },
    [refreshDevices, stopMicInternal]
  );

  const prepareVoice = useCallback(() => mixerRef.current!.prepareVoice(), []);

  const toggle = useCallback(async () => {
    const mixer = mixerRef.current!;
    try {
      setError(null);
      if (mixer.isRunning) {
        mixer.stop();
        setRunning(false);
      } else {
        await mixer.start();
        setRunning(true);
        setMuted(false);
      }
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Não foi possível iniciar o áudio.");
    }
  }, []);

  const panic = useCallback(() => {
    const mixer = mixerRef.current!;
    mixer.panic();
    setRunning(false);
    setMuted(true);
    setDuckedState(false);
  }, []);

  const setProfile = useCallback((next: NoiseProfile) => {
    mixerRef.current!.setProfile(next);
    setProfileState(next);
  }, []);

  const setVolume = useCallback((percent: number) => {
    mixerRef.current!.setVolume(percent);
    setVolumeState(Math.min(Math.max(percent, 0), POLICY.volumeCeilingPercent));
  }, []);

  const setDucked = useCallback((on: boolean, voiceRms?: number) => {
    if (duckTimer.current !== null) {
      window.clearTimeout(duckTimer.current);
      duckTimer.current = null;
    }
    mixerRef.current!.duck(on, voiceRms);
    setDuckedState(on);
  }, []);

  const testDuck = useCallback(() => {
    if (!mixerRef.current!.isRunning) return;
    if (duckTimer.current !== null) window.clearTimeout(duckTimer.current);
    setDucked(true);
    duckTimer.current = window.setTimeout(() => {
      setDucked(false);
      duckTimer.current = null;
    }, 2600);
  }, [setDucked]);

  const enableMic = useCallback(async () => {
    await startMic(inputId);
  }, [inputId, startMic]);

  const disableMic = useCallback(() => {
    stopMicInternal();
    setMicOn(false);
    setMicLevel(0);
  }, [stopMicInternal]);

  const selectInput = useCallback(
    async (id: string) => {
      setInputId(id);
      if (micRef.current) await startMic(id);
    },
    [startMic]
  );

  const selectOutput = useCallback(async (id: string) => {
    setOutputId(id);
    try {
      await mixerRef.current!.setOutputDevice(id);
    } catch {
      setError("Este navegador não permite escolher a saída de áudio.");
    }
  }, []);

  return {
    profile,
    volumePercent,
    running,
    muted,
    ducked,
    outputLevel,
    micLevel,
    micOn,
    micError,
    error,
    inputs,
    outputs,
    inputId,
    outputId,
    ceilingPercent: POLICY.volumeCeilingPercent,
    toggle,
    panic,
    setProfile,
    setVolume,
    prepareVoice,
    testDuck,
    setDucked,
    enableMic,
    disableMic,
    selectInput,
    selectOutput,
    refreshDevices,
  };
}
