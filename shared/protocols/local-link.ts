/**
 * Protocolo do link local iPhone ↔ Mac (WebSocket, mesma rede Wi-Fi).
 * Opt-in, sem internet. Versão 2 acrescenta áudio contínuo do microfone.
 *
 * Fluxo:
 *   iPhone → Mac  hello (JSON) → pacotes binários de áudio → ping/link.report
 *   Mac → iPhone  hello.ok / hello.error / pong / link.stats
 *
 * Os pacotes de áudio têm cabeçalho fixo de 12 bytes (little-endian) seguido de
 * PCM 16 bits com sinal, mono. O `seq` permite detetar perdas e reordenações; o
 * `captureTsMs` é relativo ao início da captura no iPhone e serve para medir o
 * buffer, nunca para comparar relógios entre os dois aparelhos.
 */
import type { NoiseProfile, TranscriptSegment } from "../types";

export const LOCAL_LINK_VERSION = 2;

/** Taxa recomendada: o Whisper trabalha a 16 kHz. */
export const PHONE_DEFAULT_SAMPLE_RATE = 16000;
/** Taxas que o servidor aceita e reamostra para 16 kHz. */
export const PHONE_SAMPLE_RATES = [16000, 24000, 32000, 48000] as const;
export const AUDIO_HEADER_BYTES = 12;
export const AUDIO_ENCODING = "pcm16" as const;

export interface AudioPacketHeader {
  /** Número de sequência contínuo desde o início da sessão. */
  seq: number;
  /** Milissegundos desde o início da captura (relógio do iPhone). */
  captureTsMs: number;
  /** Amostras PCM no corpo do pacote. */
  frames: number;
  /** Reservado; 0 nesta versão. */
  flags: number;
}

export interface DecodedAudioPacket {
  header: AudioPacketHeader;
  pcm: Int16Array;
}

/** Serializa cabeçalho + PCM no formato que o iOS replica em `PhoneMicLink`. */
export function encodeAudioPacket(header: AudioPacketHeader, pcm: Int16Array): Uint8Array {
  const frames = Math.min(pcm.length, 0xffff);
  const out = new Uint8Array(AUDIO_HEADER_BYTES + frames * 2);
  const view = new DataView(out.buffer);
  view.setUint32(0, header.seq >>> 0, true);
  view.setUint32(4, header.captureTsMs >>> 0, true);
  view.setUint16(8, frames, true);
  view.setUint16(10, header.flags & 0xffff, true);
  for (let i = 0; i < frames; i += 1) {
    view.setInt16(AUDIO_HEADER_BYTES + i * 2, pcm[i] as number, true);
  }
  return out;
}

/** Devolve `null` para pacotes truncados ou com tamanho incoerente. */
export function decodeAudioPacket(bytes: Uint8Array): DecodedAudioPacket | null {
  if (bytes.byteLength < AUDIO_HEADER_BYTES) return null;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const frames = view.getUint16(8, true);
  if (frames === 0) return null;
  if (bytes.byteLength < AUDIO_HEADER_BYTES + frames * 2) return null;
  const pcm = new Int16Array(frames);
  for (let i = 0; i < frames; i += 1) {
    pcm[i] = view.getInt16(AUDIO_HEADER_BYTES + i * 2, true);
  }
  return {
    header: {
      seq: view.getUint32(0, true),
      captureTsMs: view.getUint32(4, true),
      frames,
      flags: view.getUint16(10, true),
    },
    pcm,
  };
}

export interface PhoneAudioFormat {
  sampleRate: number;
  channels: 1;
  encoding: typeof AUDIO_ENCODING;
}

export interface PhoneHello {
  type: "hello";
  version: number;
  role: "iphone";
  sessionId: string;
  token: string;
  appVersion: string;
  device: string;
  audio: PhoneAudioFormat;
}

export interface PhoneHelloOk {
  type: "hello.ok";
  version: number;
  sessionId: string;
  sampleRate: number;
  /** Buffer de jitter alvo no Mac, em ms. */
  targetBufferMs: number;
}

export interface PhoneHelloError {
  type: "hello.error";
  message: string;
}

export interface PhonePing {
  type: "ping";
  id: number;
  sentAtMs: number;
}

export interface PhonePong {
  type: "pong";
  id: number;
}

export interface PhoneLinkReport {
  type: "link.report";
  /** RTT medido pelo iPhone (ida e volta), sem depender de relógios iguais. */
  rttMs: number;
  packetsSent: number;
  droppedPackets: number;
}

/** Estado do link, enviado ao iPhone e replicado na interface do Mac. */
export interface LinkStats {
  connected: boolean;
  sessionId: string | null;
  device: string | null;
  sampleRate: number;
  packetsReceived: number;
  packetsLost: number;
  lossPercent: number;
  bufferMs: number;
  rttMs: number;
  jitterMs: number;
  uptimeMs: number;
  bytesReceived: number;
}

export interface PhoneControlMessage {
  type: "bye";
}

export type PhoneClientMessage =
  | PhoneHello
  | PhonePing
  | PhoneLinkReport
  | PhoneControlMessage;

export type PhoneServerMessage =
  | PhoneHelloOk
  | PhoneHelloError
  | PhonePong
  | LinkStats;

export type LocalLinkMessage =
  | { type: "hello"; version: number; role: "mac" | "iphone"; appVersion: string }
  | { type: "transcript.partial"; segment: TranscriptSegment }
  | { type: "transcript.final"; segment: TranscriptSegment }
  | { type: "noise.state"; profile: NoiseProfile; volumePercent: number; muted: boolean }
  | { type: "control.duck"; on: boolean }
  | { type: "control.panic" }
  | { type: "error"; message: string };

export function isLocalLinkMessage(value: unknown): value is LocalLinkMessage {
  if (typeof value !== "object" || value === null) return false;
  const type = (value as { type?: unknown }).type;
  return typeof type === "string" && type in MESSAGE_TYPES;
}

const MESSAGE_TYPES: Record<LocalLinkMessage["type"], true> = {
  hello: true,
  "transcript.partial": true,
  "transcript.final": true,
  "noise.state": true,
  "control.duck": true,
  "control.panic": true,
  error: true,
};

export function isPhoneHello(value: unknown): value is PhoneHello {
  if (typeof value !== "object" || value === null) return false;
  const message = value as Partial<PhoneHello>;
  if (message.type !== "hello" || message.role !== "iphone") return false;
  if (typeof message.version !== "number") return false;
  if (typeof message.sessionId !== "string" || message.sessionId.length === 0) return false;
  if (typeof message.token !== "string") return false;
  const audio = message.audio as Partial<PhoneAudioFormat> | undefined;
  if (!audio || audio.encoding !== AUDIO_ENCODING) return false;
  if (audio.channels !== 1) return false;
  if (typeof audio.sampleRate !== "number" || !PHONE_SAMPLE_RATES.includes(audio.sampleRate as never)) {
    return false;
  }
  return true;
}
