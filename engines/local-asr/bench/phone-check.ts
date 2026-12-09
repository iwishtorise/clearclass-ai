#!/usr/bin/env bun
// Verificação ponta-a-ponta do link Wi-Fi, sem iPhone.
//
// Faz de iPhone: liga-se ao servidor LAN da ponte, anuncia-se com o token,
// envia um clipe real em pacotes de 40 ms a tempo real (com perda/jitter
// opcionais) e espera pela transcrição final do MESMO sidecar usado pela app.
//
// Uso:
//   bun run asr                                   # noutra janela
//   bun engines/local-asr/bench/phone-check.ts --clip solo-1m-limpo
//   bun engines/local-asr/bench/phone-check.ts --clip solo-1m-limpo --loss 3 --jitter 20
//
// O WER é calculado contra a referência textual de `clips.json`: o resultado só
// conta como verificação se houver texto final e WER finito.

import { readFileSync } from "node:fs";
import { join } from "node:path";
import { encodeAudioPacket } from "../../../shared/protocols/local-link";
import { wordErrorRate } from "../../../apps/desktop/src/engines/wer";

const HERE = import.meta.dir;
const CLIPS_PATH = join(HERE, "clips.json");
const BRIDGE = process.env.CLEARCLASS_ASR_BRIDGE ?? "ws://127.0.0.1:8790";
const FRAMES = 640; // 40 ms a 16 kHz
const PACKET_MS = 40;

interface Clip {
  id: string;
  pcm: string;
  reference: string;
  distanceM: number;
  noiseSnrDb: number | null;
  source: string;
}

interface Args {
  clip: string;
  lossPercent: number;
  jitterMs: number;
  profile: string;
}

function parseArgs(argv: string[]): Args {
  const args: Args = { clip: "solo-1m-limpo", lossPercent: 0, jitterMs: 0, profile: "original" };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--clip") args.clip = argv[++i] ?? args.clip;
    else if (argv[i] === "--loss") args.lossPercent = Number(argv[++i] ?? 0);
    else if (argv[i] === "--jitter") args.jitterMs = Number(argv[++i] ?? 0);
    else if (argv[i] === "--profile") args.profile = argv[++i] ?? args.profile;
  }
  return args;
}

const args = parseArgs(process.argv.slice(2));
const clips = JSON.parse(readFileSync(CLIPS_PATH, "utf8")) as Clip[];
const clip = clips.find((item) => item.id === args.clip);
if (!clip) {
  console.error(`clipe desconhecido: ${args.clip}`);
  console.error(`disponíveis: ${clips.map((item) => item.id).join(", ")}`);
  process.exit(2);
}

const raw = readFileSync(clip.pcm);
const pcm = new Int16Array(raw.buffer, raw.byteOffset, Math.floor(raw.byteLength / 2));
const durationMs = Math.round((pcm.length / 16000) * 1000);

function open(url: string): Promise<WebSocket> {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url);
    const timer = setTimeout(() => reject(new Error(`timeout a ligar a ${url}`)), 5000);
    socket.onopen = () => {
      clearTimeout(timer);
      resolve(socket);
    };
    socket.onerror = () => {
      clearTimeout(timer);
      reject(new Error(`falha a ligar a ${url}`));
    };
  });
}

function waitForJson<T>(socket: WebSocket, predicate: (message: Record<string, unknown>) => boolean, timeoutMs: number, label: string): Promise<T> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      socket.removeEventListener("message", handler);
      reject(new Error(`timeout à espera de ${label}`));
    }, timeoutMs);
    const handler = (event: MessageEvent) => {
      if (typeof event.data !== "string") return;
      let message: Record<string, unknown>;
      try {
        message = JSON.parse(event.data) as Record<string, unknown>;
      } catch {
        return;
      }
      if (!predicate(message)) return;
      clearTimeout(timer);
      socket.removeEventListener("message", handler);
      resolve(message as T);
    };
    socket.addEventListener("message", handler);
  });
}

const log = (line: string) => console.log(`[phone-check] ${line}`);

const desktop = await open(BRIDGE);
desktop.send(JSON.stringify({ cmd: "phone.serve" }));
const server = await waitForJson<{ url: string; token: string }>(
  desktop,
  (message) => message.event === "phone.server" && typeof message.token === "string",
  5000,
  "phone.server"
);
log(`servidor LAN: ${server.url}`);

const ready = waitForJson<Record<string, unknown>>(
  desktop,
  (message) => message.event === "ready" && message.source === "stream",
  30000,
  "ready(stream)"
);
desktop.send(JSON.stringify({ cmd: "start", profile: args.profile, source: "phone" }));
await ready;
log("sidecar em modo stream-stdin");

const finals: string[] = [];
const linkStats: Record<string, unknown>[] = [];
let doneResolver: (() => void) | null = null;
const done = new Promise<void>((resolve) => {
  doneResolver = resolve;
});
desktop.addEventListener("message", (event) => {
  if (typeof event.data !== "string") return;
  let message: Record<string, unknown>;
  try {
    message = JSON.parse(event.data) as Record<string, unknown>;
  } catch {
    return;
  }
  if (message.event === "final" && typeof message.text === "string") finals.push(message.text);
  else if (message.event === "link") linkStats.push(message);
  else if (message.event === "done") doneResolver?.();
});

const phone = await open(`${server.url}/phone?token=${encodeURIComponent(server.token)}`);
let rttMs = 0;
let pingSentAt = 0;
let pingId = 0;
let receivedStats = 0;
phone.addEventListener("message", (event) => {
  if (typeof event.data !== "string") return;
  let message: Record<string, unknown>;
  try {
    message = JSON.parse(event.data) as Record<string, unknown>;
  } catch {
    return;
  }
  if (message.type === "pong") rttMs = performance.now() - pingSentAt;
  else if (message.type === "link.stats") receivedStats += 1;
  else if (message.type === "hello.error") console.error(`[phone-check] servidor: ${String(message.message)}`);
});

phone.send(
  JSON.stringify({
    type: "hello",
    version: 2,
    role: "iphone",
    sessionId: `check-${Date.now()}`,
    token: server.token,
    appVersion: "bench",
    device: "phone-check",
    audio: { sampleRate: 16000, channels: 1, encoding: "pcm16" },
  })
);
await waitForJson(phone, (message) => message.type === "hello.ok", 5000, "hello.ok");
log("hello.ok — a transmitir PCM 16 kHz mono");

let seq = 0;
let sent = 0;
let dropped = 0;
let pingTimer = 0;

const streamStart = performance.now();
const totalPackets = Math.ceil(pcm.length / FRAMES);

for (let index = 0; index < totalPackets; index += 1) {
  const chunk = pcm.subarray(index * FRAMES, Math.min(pcm.length, (index + 1) * FRAMES));
  const payload = encodeAudioPacket(
    { seq, captureTsMs: index * PACKET_MS, frames: chunk.length, flags: 0 },
    chunk
  );
  seq += 1;

  if (args.lossPercent > 0 && Math.random() * 100 < args.lossPercent) {
    dropped += 1;
  } else {
    const delay = args.jitterMs > 0 ? Math.random() * args.jitterMs : 0;
    if (delay > 1) {
      setTimeout(() => phone.send(payload), delay);
    } else {
      phone.send(payload);
    }
    sent += 1;
  }

  if (performance.now() - pingTimer > 1000) {
    pingTimer = performance.now();
    pingId += 1;
    pingSentAt = performance.now();
    phone.send(JSON.stringify({ type: "ping", id: pingId, sentAtMs: Math.round(pingSentAt) }));
    phone.send(
      JSON.stringify({ type: "link.report", rttMs, packetsSent: sent, droppedPackets: dropped })
    );
  }

  // Ritmo de tempo real, compensando o tempo gasto no envio.
  const target = streamStart + (index + 1) * PACKET_MS;
  const wait = target - performance.now();
  if (wait > 0) await Bun.sleep(wait);
}

log(`${sent} pacotes enviados · ${dropped} descartados · ${durationMs} ms de áudio`);
log("à espera do flush do sidecar…");
await Bun.sleep(3500);
phone.send(JSON.stringify({ type: "bye" }));
phone.close();
desktop.send(JSON.stringify({ cmd: "stop" }));

await Promise.race([done, Bun.sleep(30000)]);

const hypothesis = finals.join(" ").trim();
const score = wordErrorRate(clip.reference, hypothesis);
const buffers = linkStats
  .map((entry) => (typeof entry.bufferMs === "number" ? entry.bufferMs : 0))
  .filter((value) => value > 0);
const maxBuffer = buffers.length ? Math.max(...buffers) : 0;
const lastBuffer = buffers.length ? buffers[buffers.length - 1] : 0;
const maxLoss = linkStats.reduce(
  (max, entry) => Math.max(max, typeof entry.lossPercent === "number" ? entry.lossPercent : 0),
  0
);

const result = {
  clip: clip.id,
  source: clip.source,
  distanceM: clip.distanceM,
  profile: args.profile,
  simulatedLossPercent: args.lossPercent,
  simulatedJitterMs: args.jitterMs,
  durationMs,
  packetsSent: sent,
  packetsDroppedBySender: dropped,
  serverLinkSamples: receivedStats,
  maxBufferMs: maxBuffer,
  lastBufferMs: lastBuffer,
  maxLossPercent: maxLoss,
  rttMs: Math.round(rttMs),
  finals: finals.length,
  hypothesis,
  reference: clip.reference,
  wer: score.wer,
  substitutions: score.substitutions,
  deletions: score.deletions,
  insertions: score.insertions,
  complete: hypothesis.length > 0 && Number.isFinite(score.wer),
};

const output = join(HERE, `phone-check-${clip.id}${args.lossPercent ? `-loss${args.lossPercent}` : ""}.json`);
await Bun.write(output, JSON.stringify(result, null, 2));

console.log("");
console.log(`clipe      ${clip.id} (${clip.source}) · ${(durationMs / 1000).toFixed(1)} s`);
console.log(`pacotes    ${sent} enviados · ${dropped} descartados pelo emissor`);
console.log(`link       buffer máx ${maxBuffer.toFixed(0)} ms · último ${lastBuffer.toFixed(0)} ms · perda máx ${maxLoss.toFixed(1)} % · RTT ${Math.round(rttMs)} ms`);
console.log(`frases     ${finals.length} finais`);
console.log(`WER        ${(score.wer * 100).toFixed(1)} %  (S ${score.substitutions} / D ${score.deletions} / I ${score.insertions})`);
console.log(`texto      ${hypothesis || "(vazio)"}`);
console.log(`guardado   ${output}`);
console.log("");

if (!result.complete) {
  console.error("FALHOU: sem transcrição final — o link não está a alimentar o sidecar.");
  process.exit(1);
}

desktop.close();
