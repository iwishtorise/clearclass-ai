import { useCallback, useEffect, useRef, useState } from "react";
import type { LinkStats } from "@shared/protocols/local-link";
import { bridgeUrl } from "../engines/asr/local";

export type MicSource = "mac" | "iphone";

export interface PhoneLink {
  source: MicSource;
  serving: boolean;
  bridgeOnline: boolean;
  url: string;
  token: string;
  connected: boolean;
  device: string | null;
  sampleRate: number;
  rttMs: number;
  bufferMs: number;
  lossPercent: number;
  jitterMs: number;
  packets: number;
  level: number;
  rmsDbfs: number | null;
  peakDbfs: number | null;
  snrDb: number | null;
  error: string | null;
  selectSource: (next: MicSource) => void;
  startServer: () => void;
  stopServer: () => void;
  stopCapture: () => void;
}

interface BridgeMessage extends Partial<LinkStats> {
  event: string;
  message?: string;
  running?: boolean;
  host?: string;
  port?: number;
  url?: string;
  token?: string;
  device?: string | null;
  rmsDbfs?: number;
  peakDbfs?: number;
  snrDb?: number;
}

/** Nível 0..1 a partir de RMS dBFS — mesma escala do medidor local. */
function levelFromDbfs(dbfs: number): number {
  return Math.min(1, Math.max(0, Math.pow(10, dbfs / 20) * 3.2));
}

/**
 * Estado do link Wi-Fi do iPhone, através da ponte local (127.0.0.1).
 * A ponte é quem fala com o telemóvel; aqui só se escolhe a fonte e se lê o estado.
 */
export function usePhoneLink(): PhoneLink {
  const socketRef = useRef<WebSocket | null>(null);
  const [source, setSource] = useState<MicSource>("mac");
  const [serving, setServing] = useState(false);
  const [bridgeOnline, setBridgeOnline] = useState(false);
  const [url, setUrl] = useState("");
  const [token, setToken] = useState("");
  const [connected, setConnected] = useState(false);
  const [device, setDevice] = useState<string | null>(null);
  const [sampleRate, setSampleRate] = useState(16000);
  const [rttMs, setRttMs] = useState(0);
  const [bufferMs, setBufferMs] = useState(0);
  const [lossPercent, setLossPercent] = useState(0);
  const [jitterMs, setJitterMs] = useState(0);
  const [packets, setPackets] = useState(0);
  const [level, setLevel] = useState(0);
  const [rmsDbfs, setRmsDbfs] = useState<number | null>(null);
  const [peakDbfs, setPeakDbfs] = useState<number | null>(null);
  const [snrDb, setSnrDb] = useState<number | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let disposed = false;
    let retry: number | null = null;

    const apply = (message: BridgeMessage) => {
      if (message.event === "phone.server") {
        setServing(message.running === true);
        if (message.url) setUrl(message.url);
        if (message.token) setToken(message.token);
        if (message.running === false) {
          setConnected(false);
          setDevice(null);
        }
        return;
      }
      if (message.event === "phone.status") {
        setConnected(message.connected === true);
        setDevice(message.device ?? null);
        if (message.connected !== true) {
          setLevel(0);
          setBufferMs(0);
          setRttMs(0);
        }
        return;
      }
      if (message.event === "link") {
        setConnected(message.connected === true);
        if (message.device) setDevice(message.device);
        if (typeof message.sampleRate === "number") setSampleRate(message.sampleRate);
        if (typeof message.rttMs === "number") setRttMs(message.rttMs);
        if (typeof message.bufferMs === "number") setBufferMs(message.bufferMs);
        if (typeof message.lossPercent === "number") setLossPercent(message.lossPercent);
        if (typeof message.jitterMs === "number") setJitterMs(message.jitterMs);
        if (typeof message.packetsReceived === "number") setPackets(message.packetsReceived);
        return;
      }
      if (message.event === "signal" && typeof message.rmsDbfs === "number") {
        setRmsDbfs(message.rmsDbfs);
        setPeakDbfs(typeof message.peakDbfs === "number" ? message.peakDbfs : null);
        setSnrDb(typeof message.snrDb === "number" ? message.snrDb : null);
        setLevel(levelFromDbfs(message.rmsDbfs));
        return;
      }
      if (message.event === "error" && message.message) setError(message.message);
    };

    const connect = () => {
      if (disposed) return;
      const socket = new WebSocket(bridgeUrl());
      socketRef.current = socket;
      socket.onopen = () => {
        setBridgeOnline(true);
        setError(null);
      };
      socket.onmessage = (event) => {
        try {
          apply(JSON.parse(String(event.data)) as BridgeMessage);
        } catch {
          /* linha de diagnóstico */
        }
      };
      socket.onerror = () => socket.close();
      socket.onclose = () => {
        if (socketRef.current === socket) socketRef.current = null;
        setBridgeOnline(false);
        if (!disposed) retry = window.setTimeout(connect, 2000);
      };
    };

    connect();
    return () => {
      disposed = true;
      if (retry !== null) window.clearTimeout(retry);
      socketRef.current?.close();
      socketRef.current = null;
    };
  }, []);

  const send = useCallback((payload: Record<string, unknown>) => {
    const socket = socketRef.current;
    if (!socket || socket.readyState !== WebSocket.OPEN) {
      setError("A ponte local não responde. Arranca-a com `bun run asr`.");
      return;
    }
    socket.send(JSON.stringify(payload));
  }, []);

  const startServer = useCallback(() => {
    setError(null);
    send({ cmd: "phone.serve" });
  }, [send]);

  const stopServer = useCallback(() => {
    send({ cmd: "phone.stop" });
    setServing(false);
    setConnected(false);
    setLevel(0);
  }, [send]);

  const stopCapture = useCallback(() => {
    send({ cmd: "stop" });
    send({ cmd: "phone.stop" });
    setConnected(false);
    setServing(false);
    setLevel(0);
  }, [send]);

  const selectSource = useCallback(
    (next: MicSource) => {
      setSource(next);
      setError(null);
      if (next === "iphone") send({ cmd: "phone.serve" });
      else stopServer();
    },
    [send, stopServer]
  );

  return {
    source,
    serving,
    bridgeOnline,
    url,
    token,
    connected,
    device,
    sampleRate,
    rttMs,
    bufferMs,
    lossPercent,
    jitterMs,
    packets,
    level,
    rmsDbfs,
    peakDbfs,
    snrDb,
    error,
    selectSource,
    startServer,
    stopServer,
    stopCapture,
  };
}
