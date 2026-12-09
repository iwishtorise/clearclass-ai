#!/usr/bin/env bun
// Ponte local entre a app (webview) e o sidecar nativo de ASR.
//
// Só escuta em 127.0.0.1. Não abre ligações para fora: o áudio nunca sai daqui.
// Arranca o sidecar só quando a app pede, e fecha-o quando a última ligação cai.
//
// Desde o link Wi-Fi, a ponte também hospeda o servidor do iPhone
// (`phone-link.ts`): o áudio recebido entra no MESMO sidecar, pelo stdin, em vez
// de abrir um segundo motor ASR.

import { handleTts } from "./tts";
import { physicalTest } from "./physical-test";
import { existsSync, mkdirSync } from "node:fs";
import { randomInt } from "node:crypto";
import { join } from "node:path";
import type { LinkStats } from "../../shared/protocols/local-link";
import { startPhoneServer, type PhoneServerHandle } from "./phone-link";

const HERE = import.meta.dir;
const ROOT = join(HERE, "../..");
const BIN = join(HERE, "sidecar/build/asr-sidecar");
// Explicit override supports A/B; never silently fall back to Small.
const MODEL = process.env.CLEARCLASS_WHISPER_MODEL ??
  join(ROOT, "models/whisper-pt-pt/ggml-large-v3-turbo-q5_0.bin");
const VAD = process.env.CLEARCLASS_VAD_MODEL ?? join(ROOT, "models/whisper-pt-pt/ggml-silero-v5.1.2.bin");
const PORT = Number(process.env.CLEARCLASS_ASR_PORT ?? 8790);
const PHONE_PORT = Number(process.env.CLEARCLASS_PHONE_PORT ?? 8791);

type Client = ServerWebSocket<{ id: number }>;
type InputSource = "mic" | "phone";

const clients = new Set<Client>();
let sidecar: ReturnType<typeof Bun.spawn> | null = null;
let runningProfile = "";
let runningSource: InputSource = "mic";
let metricsTimer: ReturnType<typeof setInterval> | null = null;
let nextClientId = 1;
let phone: PhoneServerHandle | null = null;

function broadcast(payload: string) {
  for (const client of clients) {
    try {
      client.send(payload);
    } catch {
      clients.delete(client);
    }
  }
}

function sendEvent(event: Record<string, unknown>) {
  broadcast(JSON.stringify(event));
}

async function pump(stream: ReadableStream<Uint8Array>, onLine: (line: string) => void) {
  const decoder = new TextDecoder();
  let buffer = "";
  for await (const chunk of stream) {
    buffer += decoder.decode(chunk, { stream: true });
    let index = buffer.indexOf("\n");
    while (index >= 0) {
      const line = buffer.slice(0, index).trim();
      buffer = buffer.slice(index + 1);
      if (line) onLine(line);
      index = buffer.indexOf("\n");
    }
  }
  if (buffer.trim()) onLine(buffer.trim());
}

async function metricsLoop(pid: number) {
  const probe = Bun.spawn(["ps", "-o", "rss=,pcpu=", "-p", String(pid)], { stdout: "pipe", stderr: "ignore" });
  const text = await new Response(probe.stdout).text();
  await probe.exited;
  const [rssKb, cpu] = text.trim().split(/\s+/).map(Number);
  if (!Number.isFinite(rssKb)) return;
  sendEvent({
    event: "metrics",
    rssMb: Math.round(rssKb / 1024),
    cpuPercent: Number.isFinite(cpu) ? cpu : null,
  });
}

function writePcm(pcm: Int16Array) {
  const current = sidecar;
  if (!current || runningSource !== "phone") return;
  try {
    current.stdin.write(new Uint8Array(pcm.buffer, pcm.byteOffset, pcm.byteLength));
  } catch {
    // sidecar a fechar; o pacote perde-se e o contador do link já o registou
  }
}

function ensurePhoneServer(): PhoneServerHandle {
  if (phone) return phone;
  const token = String(randomInt(0, 1_000_000)).padStart(6, "0");
  phone = startPhoneServer({
    port: PHONE_PORT,
    token,
    onAudio: writePcm,
    onStats: (stats: LinkStats) => sendEvent({ event: "link", ...stats }),
    onStatus: (connected, device) => sendEvent({ event: "phone.status", connected, device }),
  });
  console.log(`[phone] à escuta em ${phone.url} (rede local, token exigido)`);
  return phone;
}

function stopPhoneServer() {
  const current = phone;
  phone = null;
  if (!current) return;
  try {
    current.stop();
  } catch {
    // já parado
  }
  console.log("[phone] servidor parado");
  sendEvent({ event: "phone.server", running: false });
}

function startSidecar(profile = "gain", source: InputSource = "mic") {
  if (sidecar && runningProfile === profile && runningSource === source) return;
  if (sidecar) stopSidecar();
  runningProfile = profile;
  runningSource = source;
  if (!existsSync(BIN)) {
    sendEvent({
      event: "error",
      message: "O motor local não está compilado. Corre `make -C engines/local-asr/sidecar`.",
    });
    return;
  }
  if (!existsSync(MODEL)) {
    sendEvent({ event: "error", message: `Modelo Whisper em falta: ${MODEL}` });
    return;
  }

  const dumpDir = "/tmp/clearclass-asr-dump";
  mkdirSync(dumpDir, { recursive: true });
  const args = [BIN, "--model", MODEL, "--threads", "4", "--profile", profile,
    "--continuous-dump", "/tmp/clearclass-asr-continuous.wav"];
  if (existsSync(VAD)) args.push("--vad-model", VAD);
  if (source === "phone") args.push("--stream-stdin");

  sidecar = Bun.spawn(args, { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
  const proc = sidecar;
  const pid = proc.pid;
  console.log(`[asr] sidecar pid ${pid} · modelo ${MODEL} · entrada ${source}`);

  void pump(proc.stdout as ReadableStream<Uint8Array>, (line) => {
    if (line.startsWith('{"event":"final"')) {
      const { seq, confidence, inferenceMs } = JSON.parse(line);
      console.info("[asr] Whisper final", { seq, confidence, inferenceMs });
    }
    broadcast(line);
  });
  void pump(proc.stderr as ReadableStream<Uint8Array>, (line) => console.error(`[asr] ${line}`));

  void proc.exited.then((code) => {
    console.log(`[asr] sidecar terminou (${code})`);
    if (sidecar !== proc) return;
    sidecar = null;
    if (metricsTimer) {
      clearInterval(metricsTimer);
      metricsTimer = null;
    }
    sendEvent({ event: "status", listening: false, exitCode: code });
  });

  metricsTimer = setInterval(() => {
    void metricsLoop(pid).catch(() => undefined);
  }, 2000);
}

function stopSidecar() {
  if (metricsTimer) {
    clearInterval(metricsTimer);
    metricsTimer = null;
  }
  const current = sidecar;
  sidecar = null;
  if (!current) return;
  // Fecha o stdin para o sidecar drenar a fila e emitir os últimos finais.
  try {
    current.stdin.end();
  } catch {
    // stdin já fechado
  }
  // O sidecar drena a fila e pode levar dezenas de segundos a transcrever a
  // última locução numa máquina carregada. Só é morto se não sair sozinho.
  const guard = setTimeout(() => {
    try {
      current.kill();
    } catch {
      // já terminou
    }
  }, 45_000);
  void current.exited.then(() => clearTimeout(guard));
}

const server = Bun.serve<{ id: number }>({
  hostname: "127.0.0.1",
  port: PORT,
  fetch(request, srv) {
    const url = new URL(request.url);
    if (url.pathname === '/physical-test') {
      srv.timeout(request, 240);
      return physicalTest(request, MODEL, BIN, VAD);
    }
    if (url.pathname.startsWith("/tts/")) {
      srv.timeout(request, 55);
      return handleTts(request, url.pathname);
    }
    if (url.pathname === "/health") {
      return Response.json({ ok: true, sidecar: sidecar !== null, clients: clients.size, phone: phone !== null });
    }
    if (srv.upgrade(request, { data: { id: nextClientId++ } })) return undefined;
    return new Response("ClearClass AI · ponte ASR local", { status: 200 });
  },
  websocket: {
    open(ws) {
      clients.add(ws as Client);
      ws.send(JSON.stringify({ event: "bridge", ready: true, sidecar: sidecar !== null, phone: phone !== null }));
      if (phone) {
        ws.send(JSON.stringify({ event: "phone.server", running: true, ...phone }));
      }
    },
    message(ws, raw) {
      let command: { cmd?: string; profile?: string; source?: InputSource } = {};
      try {
        command = JSON.parse(String(raw)) as typeof command;
      } catch {
        return;
      }
      if (command.cmd === "start") {
        startSidecar(command.profile ?? "gain", command.source === "phone" ? "phone" : "mic");
        if (command.source === "phone") {
          const handle = ensurePhoneServer();
          ws.send(JSON.stringify({ event: "phone.server", running: true, ...handle }));
        }
      } else if (command.cmd === "stop") {
        stopSidecar();
      } else if (command.cmd === "phone.serve") {
        const handle = ensurePhoneServer();
        ws.send(
          JSON.stringify({
            event: "phone.server",
            running: true,
            host: handle.host,
            port: handle.port,
            url: handle.url,
            token: handle.token,
          })
        );
      } else if (command.cmd === "phone.stop") {
        stopPhoneServer();
      } else if (command.cmd === "ping") {
        ws.send(JSON.stringify({ event: "pong" }));
      }
    },
    close(ws) {
      clients.delete(ws as Client);
      if (clients.size === 0) {
        stopSidecar();
        stopPhoneServer();
      }
    },
  },
});

console.log(`[asr] ponte local em ws://${server.hostname}:${server.port}`);

process.on("SIGINT", () => {
  stopSidecar();
  stopPhoneServer();
  server.stop(true);
  process.exit(0);
});
process.on("SIGTERM", () => {
  stopSidecar();
  stopPhoneServer();
  server.stop(true);
  process.exit(0);
});
