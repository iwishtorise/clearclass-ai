#!/usr/bin/env bun
// Decomposição S/D/I sobre os resultados já gravados (não volta a transcrever).
// Omissões (D) são a evidência direta de palavras cortadas pelo VAD ou perdidas
// na segmentação; substituições (S) são erro do modelo.

import { readFileSync } from "node:fs";
import { join } from "node:path";

const HERE = import.meta.dir;
const { rows } = JSON.parse(readFileSync(join(HERE, "results.json"), "utf8")) as {
  rows: { clip: string; model: string; distanceM: number; trueSnrDb: number | null; hypothesis: string }[];
};
const clips = JSON.parse(readFileSync(join(HERE, "clips.json"), "utf8")) as { id: string; reference: string }[];

const normalize = (text: string) =>
  text
    .toLowerCase()
    .normalize("NFD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[^\p{L}\p{N}\s]/gu, " ")
    .split(/\s+/)
    .filter(Boolean);

function align(reference: string[], hypothesis: string[]) {
  const rows = reference.length + 1;
  const cols = hypothesis.length + 1;
  const cost: number[][] = Array.from({ length: rows }, () => new Array(cols).fill(0));
  for (let i = 0; i < rows; i += 1) cost[i][0] = i;
  for (let j = 0; j < cols; j += 1) cost[0][j] = j;
  for (let i = 1; i < rows; i += 1) {
    for (let j = 1; j < cols; j += 1) {
      const same = reference[i - 1] === hypothesis[j - 1];
      cost[i][j] = Math.min(
        cost[i - 1][j - 1] + (same ? 0 : 1),
        cost[i - 1][j] + 1,
        cost[i][j - 1] + 1
      );
    }
  }
  let i = reference.length;
  let j = hypothesis.length;
  let substituted = 0;
  let deleted = 0;
  let inserted = 0;
  while (i > 0 || j > 0) {
    if (i > 0 && j > 0 && reference[i - 1] === hypothesis[j - 1] && cost[i][j] === cost[i - 1][j - 1]) {
      i -= 1;
      j -= 1;
    } else if (i > 0 && j > 0 && cost[i][j] === cost[i - 1][j - 1] + 1) {
      substituted += 1;
      i -= 1;
      j -= 1;
    } else if (i > 0 && cost[i][j] === cost[i - 1][j] + 1) {
      deleted += 1;
      i -= 1;
    } else {
      inserted += 1;
      j -= 1;
    }
  }
  return { substituted, deleted, inserted };
}

console.log("| condição | modelo | WER | S | D | I |");
console.log("|---|---|---|---|---|---|");
let totalDeleted = 0;
let totalSubstituted = 0;
let totalInserted = 0;
for (const row of rows) {
  const reference = clips.find((clip) => clip.id === row.clip)?.reference ?? "";
  const { substituted, deleted, inserted } = align(normalize(reference), normalize(row.hypothesis));
  totalDeleted += deleted;
  totalSubstituted += substituted;
  totalInserted += inserted;
  console.log(
    `| ${row.clip} | ${row.model} | — | ${substituted} | ${deleted} | ${inserted} |`
  );
}
console.log(
  `\nTotal: ${totalSubstituted} substituições · ${totalDeleted} omissões · ${totalInserted} inserções ` +
    `em ${rows.length} execuções.`
);
