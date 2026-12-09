/**
 * Servidor de áudio do iPhone na rede local (módulo usado pela ponte ASR).
 *
 * - Escuta **apenas** no endereço IPv4 privado deste Mac, nunca em 0.0.0.0 nem
 *   atrás de um túnel. Ligações de endereços públicos são recusadas.
 * - Exige token aleatório gerado pela ponte; sem token não há upgrade.
 * - Cada ligação é uma sessão identificada; pacotes têm seq + timestamp e
 *   passam por um buffer de jitter limitado antes de entrar no sidecar.
 * - Reamostra para 16 kHz (taxa do Whisper) sem tocar no DSP nem no VAD.
 *
 * O áudio nunca é escrito em disco: sai daqui direto para o stdin do sidecar.
 */
import { networkInterfaces } from "node:os";
import {
  decodeAudioPacket,
  isPhoneHello,
  LOCAL_LINK_VERSION,
  type LinkStats,
  type PhoneClientMessage,
} from "../../shared/protocols/local-link";
import { JitterBuffer } from "../../shared/protocols/jitter";

export interface PhoneServerOptions {
  port: number;
  token: string;
  onAudio: (pcm: Int16Array) => void;
  onStats: (stats: LinkStats) => void;
  onStatus: (connected: boolean, device: string | null) => void;
  host?: string;
}

export interface PhoneServerHandle {
  host: string;
  port: number;
  url: string;
  token: string;
  stop: () => void;
}

const OUTPUT_RATE = 16000;
const STATS_INTERVAL_MS = 500;
const HANDSHAKE_TIMEOUT_MS = 8000;
const PACKET_FRAMES = OUTPUT_RATE / 25; // 40 ms, igual ao iPhone

interface PhoneSocket {
  send(data: string): void;
  close(code?: number, reason?: string): void;
}

interface Session {
  id: string;
  device: string;
  sampleRate: number;
  socket: PhoneSocket;
  buffer: JitterBuffer;
  startedAt: number;
  bytesReceived: number;
  packetsReceived: number;
  rttMs: number;
  closed: boolean;
  statsTimer: ReturnType<typeof setInterval>;
  handshakeTimer: ReturnType<typeof setTimeout> | null;
}

export function isPrivateAddress(address: string): boolean {
  if (address === "::1") return true;
  if (address.startsWith("127.")) return true;
  if (address.startsWith("10.")) return true;
  if (address.startsWith("192.168.")) return true;
  if (address.startsWith("169.254.")) return true;
  if (address.startsWith("fe80:") || address.startsWith("fc") || address.startsWith("fd")) return true;
  if (address.startsWith("::ffff:")) return isPrivateAddress(address.slice(7));
  const match = /^172\.(\d{1,3})\./.exec(address);
  if (match) {
    const second = Number(match[1]);
    return second >= 16 && second <= 31;
  }
  return false;
}

/** Endereço IPv4 privado da interface de rede (Wi-Fi primeiro). */
export function lanAddress(): string {
  const override = process.env.CLEARCLASS_PHONE_HOST?.trim();
  if (override) return override;
  const candidates: { name: string; address: string }[] = [];
  for (const [name, list] of Object.entries(networkInterfaces())) {
    for (const info of list ?? []) {
      if (info.family !== "IPv4" || info.internal) continue;
      if (!isPrivateAddress(info.address)) continue;
      candidates.push({ name, address: info.address });
    }
  }
  const rank = (name: string) => (name.startsWith("en") ? 0 : name.startsWith("bridge") ? 2 : 1);
  candidates.sort((a, b) => rank(a.name) - rank(b.name));
  return candidates[0]?.address ?? "127.0.0.1";
}

function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/** Reamostragem para 16 kHz: média em caixa ao descer, interpolação ao subir. */
export function to16k(pcm: Int16Array, fromRate: number): Int16Array {
  if (fromRate === OUTPUT_RATE) return pcm;
  const ratio = fromRate / OUTPUT_RATE;
  const outFrames = Math.max(1, Math.floor(pcm.length / ratio));
  const out = new Int16Array(outFrames);

  if (Number.isInteger(ratio)) {
    const width = ratio; // 48000 → 3, 32000 → 2
    for (let i = 0; i < outFrames; i += 1) {
      let sum = 0;
      const start = Math.floor(i * width);
      for (let j = 0; j < width; j += 1) sum += pcm[start + j] ?? 0;
      out[i] = Math.round(sum / width);
    }
    return out;
  }

  for (let i = 0; i < outFrames; i += 1) {
    const position = i * ratio;
    const index = Math.floor(position);
    const fraction = position - index;
    const a = pcm[index] ?? 0;
    const b = pcm[index + 1] ?? a;
    out[i] = Math.round(a + (b - a) * fraction);
  }
  return out;
}

export function startPhoneServer(options: PhoneServerOptions): PhoneServerHandle {
  const host = options.host ?? lanAddress();
  const port = options.port;
  const pinAttempts = new Map<string, { count: number; since: number }>();
  let active: { socket: PhoneSocket; session: Session } | null = null;

  const broadcastStats = (session: Session) => {
    const jitter = session.buffer.stats();
    const stats: LinkStats = {
      connected: !session.closed,
      sessionId: session.id,
      device: session.device,
      sampleRate: session.sampleRate,
      packetsReceived: session.packetsReceived,
      packetsLost: jitter.packetsLost,
      lossPercent: jitter.lossPercent,
      bufferMs: session.buffer.queuedMs,
      rttMs: Math.round(session.rttMs * 10) / 10,
      jitterMs: jitter.jitterMs,
      uptimeMs: Date.now() - session.startedAt,
      bytesReceived: session.bytesReceived,
    };
    options.onStats(stats);
    if (!session.closed) {
      try {
        session.socket.send(JSON.stringify({ type: "link.stats", ...stats }));
      } catch {
        /* socket já fechou */
      }
    }
  };

  const forward = (ready: Int16Array[]) => {
    for (const chunk of ready) options.onAudio(chunk);
  };

  const closeSession = (session: Session, notify: boolean) => {
    if (session.closed) return;
    session.closed = true;
    clearInterval(session.statsTimer);
    if (session.handshakeTimer) clearTimeout(session.handshakeTimer);
    session.handshakeTimer = null;
    session.buffer.reset();
    if (active?.session === session) active = null;
    if (notify) options.onStatus(false, session.device);
  };

  const server = Bun.serve({
    hostname: host,
    port,
    fetch(request, srv) {
      const url = new URL(request.url);
      const token = url.searchParams.get("token") ?? "";
      if (url.pathname === "/health") {
        if (!safeEqual(token, options.token)) return new Response("forbidden", { status: 403 });
        return Response.json({ ok: true, version: LOCAL_LINK_VERSION, host, port });
      }
      if (url.pathname !== "/phone") {
        return new Response("ClearClass AI · microfone Wi-Fi (ligação local)", { status: 404 });
      }

      // Defesa extra: mesmo com o token, um endereço público não entra.
      const remote = srv.requestIP(request);
      if (remote && !isPrivateAddress(remote.address)) {
        return new Response("apenas rede local", { status: 403 });
      }
      const peer = remote?.address ?? "unknown";
      const attempt = pinAttempts.get(peer);
      if (attempt && Date.now() - attempt.since < 60_000 && attempt.count >= 5) {
        return new Response("espera um minuto antes de tentar outro código", { status: 429 });
      }
      if (!safeEqual(token, options.token)) {
        const recent = attempt && Date.now() - attempt.since < 60_000 ? attempt : { count: 0, since: Date.now() };
        recent.count += 1;
        pinAttempts.set(peer, recent);
        return new Response("token inválido", { status: 401 });
      }
      pinAttempts.delete(peer);
      if (srv.upgrade(request)) return undefined;
      return new Response("é preciso WebSocket", { status: 426 });
    },
    websocket: {
      open(ws) {
        (ws as unknown as { _session?: Session | null })._session = null;
        const existing = active;
        if (existing) {
          // Uma sessão de cada vez: a mais recente substitui a anterior.
          const previous = existing.socket;
          closeSession(existing.session, true);
          try {
            previous.close(4001, "substituída por nova sessão");
          } catch {
            /* já fechada */
          }
        }
        const handshakeTimer = setTimeout(() => {
          const session = (ws as unknown as { _session?: Session | null })._session;
          if (!session) {
            try {
              ws.close(4002, "hello em falta");
            } catch {
              /* já fechada */
            }
          }
        }, HANDSHAKE_TIMEOUT_MS);
        (ws as unknown as { _handshake?: ReturnType<typeof setTimeout> })._handshake = handshakeTimer;
      },
      message(ws, raw) {
        const holder = ws as unknown as {
          _session?: Session | null;
          _handshake?: ReturnType<typeof setTimeout>;
        };

        if (typeof raw === "string") {
          let message: PhoneClientMessage | null = null;
          try {
            message = JSON.parse(raw) as PhoneClientMessage;
          } catch {
            return;
          }

          if (message && message.type === "hello") {
            if (!isPhoneHello(message)) {
              ws.send(JSON.stringify({ type: "hello.error", message: "hello inválido ou versão incompatível." }));
              ws.close(4003, "hello inválido");
              return;
            }
            if (!safeEqual(message.token, options.token)) {
              ws.send(JSON.stringify({ type: "hello.error", message: "Token recusado." }));
              ws.close(4003, "token recusado");
              return;
            }
            if (holder._handshake) clearTimeout(holder._handshake);
            holder._handshake = undefined;

            const session: Session = {
              id: message.sessionId,
              device: message.device || "iPhone",
              sampleRate: message.audio.sampleRate,
              socket: ws as unknown as PhoneSocket,
              buffer: new JitterBuffer({ sampleRate: OUTPUT_RATE, targetMs: 90, capacityMs: 240 }),
              startedAt: Date.now(),
              bytesReceived: 0,
              packetsReceived: 0,
              rttMs: 0,
              closed: false,
              handshakeTimer: null,
              statsTimer: setInterval(() => {
                if (session.closed) return;
                // Fecha buracos cujo prazo já passou; o resto do áudio segue já.
                const tick = session.buffer.tick(performance.now());
                forward(tick.ready);
                broadcastStats(session);
              }, STATS_INTERVAL_MS),
            };
            holder._session = session;
            active = { socket: session.socket, session };

            ws.send(
              JSON.stringify({
                type: "hello.ok",
                version: LOCAL_LINK_VERSION,
                sessionId: session.id,
                sampleRate: OUTPUT_RATE,
                targetBufferMs: 90,
              })
            );
            options.onStatus(true, session.device);
            broadcastStats(session);
            return;
          }

          if (message && message.type === "ping") {
            ws.send(JSON.stringify({ type: "pong", id: message.id }));
            return;
          }

          if (message && message.type === "link.report") {
            const session = holder._session;
            if (session && Number.isFinite(message.rttMs)) {
              session.rttMs = Math.max(0, Math.min(5000, message.rttMs));
            }
            return;
          }

          if (message && message.type === "bye") {
            const session = holder._session;
            if (session) closeSession(session, true);
            ws.close(1000, "sessão terminada pelo iPhone");
          }
          return;
        }

        const session = holder._session;
        if (!session || session.closed) return;
        const bytes =
          raw instanceof ArrayBuffer
            ? new Uint8Array(raw)
            : raw instanceof Uint8Array
              ? raw
              : new Uint8Array(raw as ArrayBufferLike);

        const decoded = decodeAudioPacket(bytes);
        if (!decoded) return;
        session.bytesReceived += bytes.byteLength;
        session.packetsReceived += 1;

        const pcm = to16k(decoded.pcm, session.sampleRate);
        if (pcm.length < PACKET_FRAMES / 2) return;
        const result = session.buffer.push(decoded.header.seq, pcm, performance.now());
        forward(result.ready);
      },
      close(ws) {
        const holder = ws as unknown as {
          _session?: Session | null;
          _handshake?: ReturnType<typeof setTimeout>;
        };
        if (holder._handshake) clearTimeout(holder._handshake);
        holder._handshake = undefined;
        const session = holder._session;
        if (session) closeSession(session, true);
      },
    },
  });

  const url = `ws://${host}:${port}`;
  return {
    host,
    port,
    url,
    token: options.token,
    stop() {
      if (active) closeSession(active.session, true);
      server.stop(true);
    },
  };
}
