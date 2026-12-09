#!/usr/bin/env bun
// Fuga dos auscultadores para o microfone.
//
// Reproduz ruído branco na SAÍDA PREDEFINIDA (tem de ser auscultadores, senão o
// teste mede os altifalantes do portátil e não prova nada) e grava o microfone em
// simultâneo. Compara o ruído captado durante a reprodução com o silêncio anterior.
//
// Uso: bun engines/local-asr/bench/leak.ts [--microphone 0] [--volume 0.35]

import { mkdirSync } from "node:fs";
import { join } from "node:path";

const HERE = import.meta.dir;
const OUT = join(HERE, "real");
mkdirSync(OUT, { recursive: true });

const micArg = process.argv.indexOf("--microphone");
const MIC = micArg > -1 ? process.argv[micArg + 1] : "0";
const volumeArg = process.argv.indexOf("--volume");
const VOLUME = volumeArg > -1 ? process.argv[volumeArg + 1] : "0.35";

async function defaultOutput(): Promise<string> {
  const proc = Bun.spawn(["system_profiler", "SPAudioDataType"], { stdout: "pipe", stderr: "ignore" });
  const text = await new Response(proc.stdout).text();
  await proc.exited;
  const lines = text.split("\n");
  let current = "";
  for (const line of lines) {
    const device = line.match(/^\s{8}(\S.*):\s*$/);
    if (device) current = device[1];
    if (line.includes("Default Output Device: Yes")) return current;
  }
  return "";
}

function isHeadphones(name: string): boolean {
  return /WH-|AirPods|Headphone|Auscultador|Bose|Sony|Beats|QuietComfort/i.test(name);
}

function meanVolumeDbfs(text: string): number | null {
  const match = text.match(/mean_volume:\s*(-?[0-9.]+) dB/);
  return match ? Number(match[1]) : null;
}

async function level(path: string, start: number, duration: number): Promise<number | null> {
  const proc = Bun.spawn(
    ["ffmpeg", "-hide_banner", "-ss", String(start), "-t", String(duration), "-i", path, "-af", "volumedetect", "-f", "null", "-"],
    { stdout: "ignore", stderr: "pipe" }
  );
  const text = await new Response(proc.stderr).text();
  await proc.exited;
  return meanVolumeDbfs(text);
}

const output = await defaultOutput();
if (!isHeadphones(output)) {
  console.log(`Saída predefinida: "${output || "desconhecida"}" — não são auscultadores.`);
  console.log("Teste NÃO executado: liga os auscultadores (ex.: WH-1000XM5) como saída predefinida e corre outra vez.");
  process.exit(2);
}

const noise = join(OUT, ".leak-noise.wav");
const make = Bun.spawn(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi",
  "-i", "anoisesrc=color=white:r=48000:amplitude=0.6:duration=8:seed=11",
  "-af", `volume=${VOLUME}`, noise]);
if ((await make.exited) !== 0) throw new Error("não consegui gerar o ruído");

const recording = join(OUT, ".leak-rec.wav");
const recorder = Bun.spawn(["ffmpeg", "-y", "-loglevel", "error", "-f", "avfoundation", "-i", `:${MIC}`,
  "-t", "11", "-ar", "16000", "-ac", "1", recording], { stdout: "ignore", stderr: "pipe" });

await Bun.sleep(1500); // silêncio antes da reprodução
const player = Bun.spawn(["afplay", "-v", "1", noise]);
await player.exited;
await recorder.exited;

const silence = await level(recording, 0.3, 1.0);
const during = await level(recording, 2.0, 5.0);
const leakDb = silence !== null && during !== null ? Math.round((during - silence) * 10) / 10 : null;

console.log(`Saída: ${output}`);
console.log(`Silêncio antes: ${silence?.toFixed(1) ?? "?"} dBFS`);
console.log(`Durante o ruído nos auscultadores: ${during?.toFixed(1) ?? "?"} dBFS`);
console.log(`Fuga para o microfone: ${leakDb ?? "?"} dB (0 = nada se ouve; >6 dB já é audível ao VAD)`);
console.log(`Gravação: ${recording}`);
