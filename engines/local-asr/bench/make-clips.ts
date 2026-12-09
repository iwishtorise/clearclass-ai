#!/usr/bin/env bun
// Gera o conjunto de teste do benchmark acústico.
//
// IMPORTANTE: a fala é sintetizada (`say -v Joana`, pt-PT) para haver referência
// textual exata e reprodutibilidade total. Distância e ruído são SIMULADOS por
// atenuação + reverberação + mistura — não substituem uma gravação real a 1 m,
// servem para ordenar condições e para o harness ficar pronto para áudio real.

import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const HERE = import.meta.dir;
const OUT = join(HERE, "clips");
mkdirSync(OUT, { recursive: true });

interface Turn {
  speaker: "a" | "b";
  text: string;
}

interface Spec {
  id: string;
  turns: Turn[];
  distanceM: number;
  noiseSnrDb: number | null; // SNR acústico alvo (fala vs ruído), medido depois
}

const SOLO: Turn[] = [
  { speaker: "a", text: "Hoje vamos estudar as bases de dados relacionais." },
  { speaker: "a", text: "A chave primária identifica cada registo de forma única." },
  { speaker: "a", text: "Na próxima aula escrevemos consultas com junções." },
];

const CONVERSA: Turn[] = [
  { speaker: "a", text: "Podes explicar o que é uma chave estrangeira?" },
  { speaker: "b", text: "É uma coluna que aponta para a chave primária de outra tabela." },
  { speaker: "a", text: "E o que acontece se apagarmos o registo original?" },
  { speaker: "b", text: "A base de dados pode recusar a operação, se a regra estiver definida." },
];

const specs: Spec[] = [
  { id: "solo-30cm-limpo", turns: SOLO, distanceM: 0.3, noiseSnrDb: null },
  { id: "solo-1m-limpo", turns: SOLO, distanceM: 1, noiseSnrDb: null },
  { id: "solo-2m-limpo", turns: SOLO, distanceM: 2, noiseSnrDb: null },
  { id: "solo-3m-limpo", turns: SOLO, distanceM: 3, noiseSnrDb: null },
  { id: "solo-1m-ruido-medio", turns: SOLO, distanceM: 1, noiseSnrDb: 15 },
  { id: "solo-1m-ruido-forte", turns: SOLO, distanceM: 1, noiseSnrDb: 5 },
  { id: "conversa-1m-limpo", turns: CONVERSA, distanceM: 1, noiseSnrDb: null },
  { id: "conversa-2m-limpo", turns: CONVERSA, distanceM: 2, noiseSnrDb: null },
  { id: "conversa-2m-ruido-medio", turns: CONVERSA, distanceM: 2, noiseSnrDb: 10 },
];

/** Atenuação de distância (esfera) + reverberação crescente como proxy de sala. */
function distanceFilters(distanceM: number): { volumeDb: number; echo: string | null } {
  const volumeDb = 20 * Math.log10(0.3 / distanceM); // 0 · -10,5 · -16,5 · -20 dB
  if (distanceM <= 0.35) return { volumeDb, echo: null };
  const delay1 = Math.round(12 * distanceM);
  const delay2 = Math.round(27 * distanceM);
  const decay = Math.min(0.55, 0.18 + 0.11 * distanceM);
  return { volumeDb, echo: `aecho=0.8:${decay.toFixed(2)}:${delay1}|${delay2}:0.35|0.22` };
}

async function run(cmd: string[], { required = false } = {}): Promise<{ code: number; out: string }> {
  const proc = Bun.spawn(cmd, { stdout: "pipe", stderr: "pipe" });
  const out = await new Response(proc.stdout).text();
  const err = await new Response(proc.stderr).text();
  const code = await proc.exited;
  if (required && code !== 0) {
    throw new Error(`${cmd[0]} falhou (${code}): ${err.trim().split("\n").slice(-2).join(" | ")}`);
  }
  return { code, out: out + err };
}

function meanVolumeDbfs(text: string): number | null {
  const match = text.match(/mean_volume:\s*(-?[0-9.]+) dB/);
  return match ? Number(match[1]) : null;
}

async function sayToWav(turn: Turn, index: number, path: string) {
  const aiff = join(OUT, `.tmp-${index}.aiff`);
  // Duas "vozes" sintéticas distintas para a conversa: ritmo e tom diferentes.
  // Duas "vozes": o ritmo distingue os falantes. Só existe uma voz pt-PT no sistema,
  // por isso não se finge sotaques diferentes — a diferença é de cadência.
  const rate = turn.speaker === "a" ? "175" : "215";
  await run(["say", "-v", "Joana", "-r", rate, "-o", aiff, turn.text], { required: true });
  await run(["ffmpeg", "-y", "-loglevel", "error", "-i", aiff, "-ar", "16000", "-ac", "1", path], { required: true });
}

const manifest: unknown[] = [];

for (const spec of specs) {
  const parts: string[] = [];
  for (let i = 0; i < spec.turns.length; i += 1) {
    const path = join(OUT, `.turn-${i}.wav`);
    await sayToWav(spec.turns[i], i, path);
    parts.push(path);
  }

  // fala contínua, com pausa curta entre turnos
  const silence = join(OUT, ".pause.wav");
  await run(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono", "-t", "0.45", silence], { required: true });
  const listFile = join(OUT, ".concat.txt");
  const sequence = parts.flatMap((part, i) => (i === 0 ? [part] : [silence, part]));
  writeFileSync(listFile, sequence.map((file) => `file '${file}'`).join("\n"));
  const speechWav = join(OUT, `${spec.id}-fala.wav`);
  await run(["ffmpeg", "-y", "-loglevel", "error", "-f", "concat", "-safe", "0", "-i", listFile, "-ar", "16000", "-ac", "1", speechWav], { required: true });

  const { volumeDb, echo } = distanceFilters(spec.distanceM);
  const processed = join(OUT, `${spec.id}-fala-atenuada.wav`);
  const chain = [`volume=${volumeDb.toFixed(1)}dB`, echo].filter(Boolean).join(",");
  await run(["ffmpeg", "-y", "-loglevel", "error", "-i", speechWav, "-af", chain, "-ar", "16000", "-ac", "1", processed], { required: true });

  const speechLevel = meanVolumeDbfs((await run(["ffmpeg", "-hide_banner", "-i", processed, "-af", "volumedetect", "-f", "null", "-"])).out);
  if (speechLevel === null) throw new Error(`sem nível de fala em ${spec.id}`);

  let trueSnrDb: number | null = null;
  let noiseLevelDbfs: number | null = null;
  let final = processed;
  if (spec.noiseSnrDb !== null) {
    // ruído de base, medido — o nível final é escolhido para atingir o SNR alvo
    const noiseSource = join(OUT, ".noise.wav");
    await run(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi",
               "-i", "anoisesrc=color=pink:r=16000:amplitude=0.05:duration=60:seed=7",
               "-ar", "16000", "-ac", "1", noiseSource], { required: true });
    const sourceLevel = meanVolumeDbfs((await run(["ffmpeg", "-hide_banner", "-i", noiseSource, "-af", "volumedetect", "-f", "null", "-"])).out);
    if (sourceLevel === null) throw new Error(`sem nível de ruído em ${spec.id}`);
    const noiseGainDb = speechLevel - spec.noiseSnrDb - sourceLevel;
    const noiseWav = join(OUT, `${spec.id}-ruido.wav`);
    await run(["ffmpeg", "-y", "-loglevel", "error", "-i", noiseSource, "-af", `volume=${noiseGainDb.toFixed(1)}dB`,
               "-ar", "16000", "-ac", "1", noiseWav], { required: true });
    noiseLevelDbfs = meanVolumeDbfs((await run(["ffmpeg", "-hide_banner", "-i", noiseWav, "-af", "volumedetect", "-f", "null", "-"])).out);
    if (noiseLevelDbfs === null) throw new Error(`sem nível de ruído medido em ${spec.id}`);
    trueSnrDb = Math.round((speechLevel - noiseLevelDbfs) * 10) / 10;

    const mixed = join(OUT, `${spec.id}.wav`);
    await run(["ffmpeg", "-y", "-loglevel", "error", "-i", processed, "-i", noiseWav,
               "-filter_complex", "[0:a][1:a]amix=inputs=2:duration=first:normalize=0",
               "-ar", "16000", "-ac", "1", mixed], { required: true });
    final = mixed;
  }

  const pcm = join(OUT, `${spec.id}.pcm`);
  await run(["ffmpeg", "-y", "-loglevel", "error", "-i", final, "-f", "s16le", "-ar", "16000", "-ac", "1", pcm], { required: true });

  manifest.push({
    id: spec.id,
    pcm,
    distanceM: spec.distanceM,
    noiseSnrDb: spec.noiseSnrDb,
    noiseLevelDbfs,
    trueSnrDb,
    speechLevelDbfs: speechLevel,
    sentences: spec.turns.map((turn) => turn.text),
    reference: spec.turns.map((turn) => turn.text).join(" "),
    speakers: spec.turns.length > 1 ? "multi" : "single",
    source: "sintese-pt-pt + distancia simulada",
  });
  console.log(`${spec.id}: ${parts.length} turnos · fala ${speechLevel?.toFixed(1)} dBFS · SNR real ${trueSnrDb ?? "—"} dB`);
}

writeFileSync(join(HERE, "clips.json"), JSON.stringify(manifest, null, 2));
console.log(`\nmanifesto: ${join(HERE, "clips.json")}`);
