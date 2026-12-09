#!/usr/bin/env bun
// Corre o benchmark acústico: cada clipe × cada modelo, sempre no perfil `original`
// (o DSP não entra nesta medição), e calcula WER, latência, frases perdidas,
// qualidade do sinal e possíveis cortes do VAD nas fronteiras.
//
// Uso: bun engines/local-asr/bench/run.ts [--models base,small-q5_1,small]

import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { wordErrorRate, words } from "../../../apps/desktop/src/engines/wer";

const HERE = import.meta.dir;
const ROOT = join(HERE, "../../..");
const SIDECAR = join(HERE, "../sidecar/build/asr-sidecar");
const MODELS_DIR = join(ROOT, "models/whisper-pt-pt");
const VAD = join(MODELS_DIR, "ggml-silero-v5.1.2.bin");

const modelArg = process.argv.indexOf("--models");
const models =
  modelArg > -1
    ? (process.argv[modelArg + 1] ?? "").split(",").filter(Boolean)
    : ["base", "small-q5_1", "small"];

interface Clip {
  id: string;
  pcm: string;
  distanceM: number;
  noiseSnrDb: number | null;
  trueSnrDb: number | null;
  speechLevelDbfs: number | null;
  sentences: string[];
  reference: string;
  speakers: string;
  source: string;
}

interface FinalEvent {
  event: string;
  text: string;
  inferenceMs: number;
  rmsDbfs: number;
  peakDbfs: number;
  snrDb: number;
  clipped: boolean;
  firstWordMs: number;
  lastWordMs: number;
  speechMs: number;
  words: number;
}

const manifestArg = process.argv.indexOf("--manifest");
const manifestPath = manifestArg > -1 ? process.argv[manifestArg + 1] : join(HERE, "clips.json");
const allClips = JSON.parse(readFileSync(manifestPath, "utf8")) as Clip[];
const clipArg = process.argv.indexOf("--clips");
const filter = clipArg > -1 ? (process.argv[clipArg + 1] ?? "").split(",") : null;
const clips = filter ? allClips.filter((clip) => filter.some((id) => clip.id.includes(id))) : allClips;

async function transcribe(clip: Clip, model: string): Promise<FinalEvent[]> {
  const proc = Bun.spawn(
    [SIDECAR, "--model", join(MODELS_DIR, `ggml-${model}.bin`), "--vad-model", VAD,
     "--threads", "4", "--profile", "original", "--from-file", clip.pcm, "--flush-wait-ms", "30000"],
    { stdin: "ignore", stdout: "pipe", stderr: "ignore" }
  );
  const text = await new Response(proc.stdout).text();
  await proc.exited;
  const finals: FinalEvent[] = [];
  let done = false;
  for (const line of text.split("\n")) {
    if (!line.startsWith("{")) continue;
    try {
      const event = JSON.parse(line) as FinalEvent;
      if (event.event === "final") finals.push(event);
      if (event.event === "done") done = true;
    } catch {
      // linha parcial
    }
  }
  if (!done) throw new Error(`${clip.id}/${model}: o sidecar saiu sem sinalizar done`);
  return finals;
}

/** Fração das palavras de uma frase que aparecem na hipótese (multiset). */
function coverage(sentence: string, hypothesis: string): number {
  const target = words(sentence);
  if (target.length === 0) return 1;
  const pool = new Map<string, number>();
  for (const word of words(hypothesis)) pool.set(word, (pool.get(word) ?? 0) + 1);
  let hits = 0;
  for (const word of target) {
    const available = pool.get(word) ?? 0;
    if (available > 0) {
      hits += 1;
      pool.set(word, available - 1);
    }
  }
  return hits / target.length;
}

interface Row {
  clip: string;
  model: string;
  distanceM: number;
  noise: string;
  trueSnrDb: number | null;
  wer: number;
  missed: number;
  utterances: number;
  latencyMeanMs: number;
  latencyMaxMs: number;
  rmsDbfs: number;
  peakDbfs: number;
  snrEstDb: number;
  vadStartClip: number;
  vadEndClip: number;
  hypothesis: string;
}

const rows: Row[] = [];

for (const clip of clips) {
  for (const model of models) {
    const t0 = Date.now();
    const finals = await transcribe(clip, model);
    const hypothesis = finals.map((event) => event.text).join(" ");
    const wer = wordErrorRate(clip.reference, hypothesis);
    const missed = clip.sentences.filter((sentence) => coverage(sentence, hypothesis) < 0.6).length;
    const latencies = finals.map((event) => event.inferenceMs);
    const mean = (values: number[]) => (values.length ? values.reduce((a, b) => a + b, 0) / values.length : 0);
    const vadStartClip = finals.filter((event) => event.firstWordMs >= 0 && event.firstWordMs < 30).length;
    const vadEndClip = finals.filter(
      (event) => event.lastWordMs > 0 && event.speechMs - event.lastWordMs < 30
    ).length;

    rows.push({
      clip: clip.id,
      model,
      distanceM: clip.distanceM,
      noise: clip.noiseSnrDb === null ? "sem ruído" : `SNR ${clip.noiseSnrDb} dB`,
      trueSnrDb: clip.trueSnrDb,
      wer: Math.round(wer.wer * 1000) / 10,
      missed,
      utterances: finals.length,
      latencyMeanMs: Math.round(mean(latencies)),
      latencyMaxMs: latencies.length ? Math.max(...latencies) : 0,
      rmsDbfs: Math.round(mean(finals.map((e) => e.rmsDbfs)) * 10) / 10,
      peakDbfs: finals.length ? Math.max(...finals.map((e) => e.peakDbfs)) : -120,
      snrEstDb: Math.round(mean(finals.map((e) => e.snrDb)) * 10) / 10,
      vadStartClip,
      vadEndClip,
      hypothesis,
    });
    console.log(
      `${clip.id.padEnd(24)} ${model.padEnd(10)} WER ${String(rows.at(-1)!.wer).padStart(5)}% · ` +
        `frases perdidas ${missed}/${clip.sentences.length} · ${Date.now() - t0}ms total`
    );
  }
}

writeFileSync(join(HERE, "results.json"), JSON.stringify({ generatedAt: new Date().toISOString(), rows }, null, 2));

console.log("\n| clipe | modelo | d | WER | perdidas | latência | SNR est. | corte início/fim |");
console.log("|---|---|---|---|---|---|---|---|");
for (const row of rows) {
  console.log(
    `| ${row.clip} | ${row.model} | ${row.distanceM} m | ${row.wer}% | ${row.missed}/${clipCount(row.clip)} | ` +
      `${row.latencyMeanMs} ms | ${row.snrEstDb} dB | ${row.vadStartClip}/${row.vadEndClip} |`
  );
}

function clipCount(id: string): number {
  return clips.find((clip) => clip.id === id)?.sentences.length ?? 0;
}

console.log(`\nresultados: ${join(HERE, "results.json")}`);
