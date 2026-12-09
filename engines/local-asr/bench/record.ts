#!/usr/bin/env bun
// Grava o conjunto REAL do benchmark: mesma frase a 30 cm, 1 m, 2 m e 3 m.
//
// Cada take tem 2 s de silêncio antes da fala, para se medir o ruído de sala no
// mesmo ponto e obter um SNR acústico *medido* (não o estimado pela app).
//
// Uso: bun engines/local-asr/bench/record.ts [--microphone 0]

import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const HERE = import.meta.dir;
const OUT = join(HERE, "real");
mkdirSync(OUT, { recursive: true });

const micArg = process.argv.indexOf("--microphone");
const MIC = micArg > -1 ? process.argv[micArg + 1] : "0";

const SENTENCES = [
  "Hoje vamos estudar as bases de dados relacionais.",
  "A chave primária identifica cada registo de forma única.",
  "Na próxima aula escrevemos consultas com junções.",
];

const DISTANCES = [
  { id: "30cm", label: "30 cm" },
  { id: "1m", label: "1 m" },
  { id: "2m", label: "2 m" },
  { id: "3m", label: "3 m" },
];

const stdin = Bun.stdin.stream().getReader();

async function readLine(prompt: string): Promise<string> {
  process.stdout.write(prompt);
  const { value } = await stdin.read();
  return new TextDecoder().decode(value ?? new Uint8Array()).trim();
}

async function record(path: string, seconds: number) {
  const proc = Bun.spawn(
    ["ffmpeg", "-y", "-loglevel", "error", "-f", "avfoundation", "-i", `:${MIC}`,
     "-t", String(seconds), "-ar", "16000", "-ac", "1", path],
    { stdout: "ignore", stderr: "pipe" }
  );
  const error = await new Response(proc.stderr).text();
  const code = await proc.exited;
  if (code !== 0) throw new Error(`gravação falhou: ${error.trim().split("\n").slice(-1)}`);
}

function meanVolumeDbfs(text: string): number | null {
  const match = text.match(/mean_volume:\s*(-?[0-9.]+) dB/);
  return match ? Number(match[1]) : null;
}

async function levelOf(path: string, start: number, duration: number, filter = "volumedetect"): Promise<number | null> {
  const proc = Bun.spawn(
    ["ffmpeg", "-hide_banner", "-ss", String(start), "-t", String(duration), "-i", path, "-af", filter, "-f", "null", "-"],
    { stdout: "ignore", stderr: "pipe" }
  );
  const text = await new Response(proc.stderr).text();
  await proc.exited;
  return meanVolumeDbfs(text);
}

const manifest: unknown[] = [];
console.log("Conjunto real: 3 frases por distância. Lê ao ritmo normal, virado para o Mac.\n");

for (const distance of DISTANCES) {
  const prompt = SENTENCES.join(" ");
  console.log(`\n=== ${distance.label} ===`);
  console.log(`Texto: "${prompt}"`);
  await readLine(`Prime Enter, depois espera 2 s em silêncio e lê a frase inteira. `);

  const wav = join(OUT, `${distance.id}.wav`);
  await record(wav, 14);
  const pcm = join(OUT, `${distance.id}.pcm`);
  const convert = Bun.spawn(["ffmpeg", "-y", "-loglevel", "error", "-i", wav, "-f", "s16le", "-ar", "16000", "-ac", "1", pcm]);
  if ((await convert.exited) !== 0) throw new Error("conversão para PCM falhou");

  const noise = await levelOf(wav, 0, 2);
  const speech = await levelOf(wav, 2, 12);
  const trueSnrDb = noise !== null && speech !== null ? Math.round((speech - noise) * 10) / 10 : null;
  manifest.push({
    id: `real-${distance.id}`,
    pcm,
    distanceM: Number.parseFloat(distance.id.replace("cm", "0.3").replace("m", "")),
    noiseSnrDb: trueSnrDb,
    noiseFloorDbfs: noise,
    speechLevelDbfs: speech,
    trueSnrDb,
    sentences: SENTENCES,
    reference: prompt,
    speakers: "single",
    source: "gravacao-real",
  });
  console.log(`  ruído de sala ${noise?.toFixed(1) ?? "?"} dBFS · fala ${speech?.toFixed(1) ?? "?"} dBFS · SNR medido ${trueSnrDb ?? "?"} dB`);
}

writeFileSync(join(HERE, "real.json"), JSON.stringify(manifest, null, 2));
console.log(`\nmanifesto real: ${join(HERE, "real.json")}`);
console.log("Corre: bun engines/local-asr/bench/run.ts --manifest engines/local-asr/bench/real.json");

