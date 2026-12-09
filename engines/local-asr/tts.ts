import { existsSync, readFileSync, statSync } from "node:fs";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

const cli = process.env.CLEARCLASS_PIPER_BIN;
const python = process.env.CLEARCLASS_PIPER_PYTHON ??
  (process.platform === "darwin" ? "/usr/bin/python3" : Bun.which("python3"));
const worker = join(import.meta.dir, "piper-worker.py");
const say = "/usr/bin/say";
const joana = { id: "pt-PT-joana", label: "Joana (PT-PT, macOS)", lang: "pt-PT" };
let installedJoana: Promise<boolean> | undefined;
const hasJoana = () => installedJoana ??= (async () => {
  if (!existsSync(say)) return false;
  const process = Bun.spawn([say, "-v", "?"], { stdout: "pipe", stderr: "ignore" });
  const list = await new Response(process.stdout).text();
  return await process.exited === 0 && /^Joana\s+pt_PT\s/m.test(list);
})().catch(() => false);
const configuredModel = process.env.CLEARCLASS_PIPER_MODEL;
const piperVoice = { id: "pt-PT-piper", label: "Piper (PT-PT)", lang: "pt-PT" };
function hasPiper(): boolean {
  if (!configuredModel || !(cli || python)) return false;
  try {
    const config = JSON.parse(readFileSync(configuredModel + ".json", "utf8"));
    return statSync(configuredModel).size > 1024 && Number.isFinite(config.audio?.sample_rate);
  } catch {
    return false;
  }
}

const allowedOrigins = new Set([
  "http://127.0.0.1:5273", "http://localhost:5273", "tauri://localhost", "http://tauri.localhost",
  process.env.CLEARCLASS_DESKTOP_ORIGIN,
]);
let busy = false;

export async function handleTts(request: Request, path: string): Promise<Response> {
  const origin = request.headers.get("Origin");
  if (origin && !allowedOrigins.has(origin)) return new Response(null, { status: 403 });
  const headers = {
    ...(origin ? { "Access-Control-Allow-Origin": origin } : {}),
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Access-Control-Expose-Headers": "Server-Timing",
    "Cache-Control": "no-store",
    Vary: "Origin",
  };
  const error = (message: string, status: number) => Response.json({ message }, { status, headers });
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
  const macVoice = await hasJoana();
  if (path === "/tts/voices" && request.method === "GET") {
    const list = macVoice ? [joana] : [];
    if (hasPiper()) list.push(piperVoice);
    return Response.json(list, { headers });
  }
  if (path !== "/tts/speak" || request.method !== "POST") return error("Rota de síntese inválida.", 404);
  if (request.headers.get("Content-Type") !== "application/json") return error("Formato inválido.", 415);
  if (Number(request.headers.get("Content-Length")) > 8192) return error("Pedido demasiado longo.", 413);

  const input = await request.json().catch(() => null) as { text?: unknown; voiceId?: unknown; rate?: unknown } | null;
  const text = typeof input?.text === "string" ? input.text.trim() : "";
  const useJoana = macVoice && input?.voiceId === joana.id;
  const model = input?.voiceId === piperVoice.id && hasPiper() ? configuredModel : undefined;
  if (!text || text.length > 1200 || (!useJoana && !model)) return error("Texto ou voz inválidos.", 400);
  if (busy) return error("A ponte está a sintetizar outro pedido.", 429);

  const rate = typeof input?.rate === "number" && Number.isFinite(input.rate)
    ? Math.max(0.8, Math.min(2.0, input.rate)) : 1.15;
  const start = performance.now();
  const engine = useJoana ? "Joana" : "Piper";
  const signal = AbortSignal.timeout(40_000);
  let temporary: string | undefined;
  busy = true;
  try {
    let command: string[];
    if (useJoana) {
      temporary = await mkdtemp(join(tmpdir(), "clearclass-tts-"));
      const inputPath = join(temporary, "phrase.txt");
      await writeFile(inputPath, text);
      // Joana's normal measured rate is about 175 wpm. This is an approximate
      // product multiplier; the UI presets are calibrated by rendered duration.
      command = [say, "-v", "Joana", "-r", String(Math.round(175 * rate)),
        "--file-format=WAVE", "--data-format=LEI16@22050", "-f", inputPath,
        "-o", join(temporary, "speech.wav")];
    } else {
      command = cli
        ? [cli, "-m", model!, "-c", model + ".json", "-f", "-", "--length-scale", String(1 / rate)]
        : [python!, worker, model!, String(1 / rate)];
    }
    const process = Bun.spawn(command, {
      stdin: useJoana ? "ignore" : new Blob([text + "\n"]), stdout: "pipe", stderr: "pipe", signal,
    });
    const [stdout, stderr, code] = await Promise.all([
      new Response(process.stdout).bytes(), new Response(process.stderr).text(), process.exited,
    ]);
    if (code !== 0) {
      console.error("[tts] falha", { engine, code, stderr: stderr.slice(-2000) });
      return error(signal.aborted ? `Tempo limite de síntese excedido (${engine}).` : `Falha na síntese local (${engine}).`, 502);
    }
    const wav = temporary ? await readFile(join(temporary, "speech.wav")) : stdout;
    if (wav.byteLength <= 44 || new TextDecoder().decode(wav.subarray(0, 4)) !== "RIFF") {
      return error(`${engine} não produziu áudio WAV válido.`, 502);
    }
    const elapsed = Math.round(performance.now() - start);
    console.info("[tts] WAV", { engine, voice: input?.voiceId, bytes: wav.byteLength, ms: elapsed });
    return new Response(wav, { headers: { ...headers, "Content-Type": "audio/wav",
      "Server-Timing": `tts;dur=${elapsed}` } });
  } catch (cause) {
    console.error("[tts] falha na síntese local", { engine, cause });
    return error(`Falha ao executar a síntese local (${engine}).`, 502);
  } finally {
    if (temporary) await rm(temporary, { recursive: true, force: true }).catch(console.error);
    busy = false;
  }
}
