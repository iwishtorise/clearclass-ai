#!/usr/bin/env bun
// Comparação objetiva dos três perfis de captação sobre o MESMO áudio.
//
// Uso:
//   bun engines/local-asr/compare.ts --audio /tmp/x.pcm --reference "texto dito"
//
// O sidecar corre em modo `--compare`: segmenta uma única vez com o Silero VAD e
// transcreve cada frase com original, gain e denoise+gain. O WER é calculado
// contra a transcrição de referência (a mesma para os três), com o mesmo
// `wordErrorRate` que a app usa no painel.

import { existsSync } from "node:fs";
import { join } from "node:path";
import { wordErrorRate } from "../../apps/desktop/src/engines/wer";

const HERE = import.meta.dir;
const ROOT = join(HERE, "../..");
const SIDECAR = join(HERE, "sidecar/build/asr-sidecar");
const fullSmallModel = join(ROOT, "models/whisper-pt-pt/ggml-small.bin");
const quantizedSmallModel = join(ROOT, "models/whisper-pt-pt/ggml-small-q5_1.bin");
const MODEL = process.env.CLEARCLASS_WHISPER_MODEL ??
  (existsSync(fullSmallModel) ? fullSmallModel : quantizedSmallModel);
const VAD = join(ROOT, "models/whisper-pt-pt/ggml-silero-v5.1.2.bin");

interface Args {
  audio: string;
  reference: string;
  note: string;
}

function parseArgs(argv: string[]): Args {
  const args: Args = { audio: "", reference: "", note: "" };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--audio") args.audio = argv[++i] ?? "";
    else if (argv[i] === "--reference") args.reference = argv[++i] ?? "";
    else if (argv[i] === "--note") args.note = argv[++i] ?? "";
  }
  return args;
}

interface CompareEvent {
  event: string;
  profile?: string;
  text?: string;
  seq?: number;
  inferenceMs?: number;
  rmsDbfs?: number;
  peakDbfs?: number;
  snrDb?: number;
  gainDb?: number;
  outRmsDbfs?: number;
  outPeakDbfs?: number;
  clipped?: boolean;
  message?: string;
}

const args = parseArgs(process.argv.slice(2));
if (!args.audio || !args.reference) {
  console.error('uso: bun engines/local-asr/compare.ts --audio ficheiro.pcm --reference "texto"');
  process.exit(2);
}
if (!existsSync(SIDECAR)) {
  console.error("sidecar não compilado: make -C engines/local-asr/sidecar");
  process.exit(2);
}

const child = Bun.spawn(
  [SIDECAR, "--model", MODEL, "--vad-model", VAD, "--threads", "4", "--compare", "--from-file", args.audio],
  { stdin: "ignore", stdout: "pipe", stderr: "pipe" }
);

const events: CompareEvent[] = [];
const errors: string[] = [];

async function pump(stream: ReadableStream<Uint8Array>) {
  const decoder = new TextDecoder();
  let buffer = "";
  for await (const chunk of stream) {
    buffer += decoder.decode(chunk, { stream: true });
    let index = buffer.indexOf("\n");
    while (index >= 0) {
      const line = buffer.slice(0, index).trim();
      buffer = buffer.slice(index + 1);
      if (line.startsWith("{")) {
        try {
          const event = JSON.parse(line) as CompareEvent;
          if (event.event === "compare") events.push(event);
          else if (event.event === "error") errors.push(event.message ?? "erro");
        } catch {
          // linha de diagnóstico
        }
      }
      index = buffer.indexOf("\n");
    }
  }
}

await Promise.all([
  pump(child.stdout as ReadableStream<Uint8Array>),
  pump(child.stderr as ReadableStream<Uint8Array>),
]);
await child.exited;

if (errors.length > 0) {
  console.error("erros do sidecar:", errors.join(" · "));
}
if (events.length === 0) {
  console.error("sem eventos de comparação — verifica o áudio de entrada");
  process.exit(1);
}

const profiles = ["original", "gain", "denoise"] as const;

interface Row {
  profile: string;
  segments: number;
  wer: number;
  substitutions: number;
  deletions: number;
  insertions: number;
  latencyMs: number;
  gainDb: number;
  outRms: number;
  outPeak: number;
  clipped: number;
  reference: string;
  hypothesis: string;
}

const rows: Row[] = profiles.map((profile) => {
  const mine = events.filter((event) => event.profile === profile).sort((a, b) => (a.seq ?? 0) - (b.seq ?? 0));
  const hypothesis = mine.map((event) => (event.text ?? "").trim()).filter(Boolean).join(" ");
  const wer = wordErrorRate(args.reference, hypothesis);
  const latency = mine.reduce((total, event) => total + (event.inferenceMs ?? 0), 0) / Math.max(1, mine.length);
  const gain = mine.reduce((total, event) => total + (event.gainDb ?? 0), 0) / Math.max(1, mine.length);
  const outRms = mine.reduce((total, event) => total + (event.outRmsDbfs ?? 0), 0) / Math.max(1, mine.length);
  const outPeak = Math.max(...mine.map((event) => event.outPeakDbfs ?? -120));
  return {
    profile,
    segments: mine.length,
    wer: wer.wer,
    substitutions: wer.substitutions,
    deletions: wer.deletions,
    insertions: wer.insertions,
    latencyMs: Math.round(latency),
    gainDb: Math.round(gain * 10) / 10,
    outRms: Math.round(outRms * 10) / 10,
    outPeak: Math.round(outPeak * 10) / 10,
    clipped: mine.filter((event) => event.clipped).length,
    reference: args.reference,
    hypothesis,
  };
});

const first = events[0];
console.log("");
console.log(args.note ? `Amostra: ${args.note}` : "Amostra");
console.log(
  `Entrada: RMS ${first.rmsDbfs?.toFixed(1)} dBFS · pico ${first.peakDbfs?.toFixed(1)} dBFS · SNR≈ ${first.snrDb?.toFixed(1)} dB`
);
console.log("");
console.log("perfil      | frases | WER    | S/D/I      | latência | ganho  | RMS saída | pico saída | clipping");
console.log("------------|--------|--------|------------|----------|--------|-----------|------------|---------");
for (const row of rows) {
  console.log(
    `${row.profile.padEnd(11)} | ${String(row.segments).padStart(6)} | ${(row.wer * 100).toFixed(1).padStart(5)}% | ` +
      `${String(row.substitutions).padStart(2)}/${String(row.deletions).padStart(2)}/${String(row.insertions).padStart(2)}` +
      `      | ${String(row.latencyMs).padStart(6)}ms | ${String(row.gainDb).padStart(5)}dB | ` +
      `${String(row.outRms).padStart(7)}dB | ${String(row.outPeak).padStart(8)}dB | ${row.clipped}`
  );
}
console.log("");
for (const row of rows) {
  console.log(`[${row.profile}] ${row.hypothesis || "(vazio)"}`);
}
console.log("");

const jsonPath = args.audio.replace(/\.pcm$/, "") + "-comparison.json";
await Bun.write(
  jsonPath,
  JSON.stringify({ audio: args.audio, reference: args.reference, note: args.note, rows }, null, 2)
);
console.log(`resultado guardado em ${jsonPath}`);
