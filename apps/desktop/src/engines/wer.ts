export interface WerResult {
  wer: number;
  substitutions: number;
  deletions: number;
  insertions: number;
  errors: number;
  words: number;
  correct: number;
}

/** Normaliza para comparação: minúsculas, sem acentos nem pontuação. */
export function words(text: string): string[] {
  return text
    .toLowerCase()
    .normalize("NFD")
    .replace(/\p{Diacritic}/gu, "")
    .replace(/[^\p{L}\p{N}\s]/gu, " ")
    .trim()
    .split(/\s+/)
    .filter(Boolean);
}

/**
 * WER com distância de Levenshtein ao nível da palavra.
 * Depois de preencher a matriz, refaz o caminho ótimo para contar
 * substituições, eliminações e inserções separadamente.
 */
export function wordErrorRate(reference: string, hypothesis: string): WerResult {
  const ref = words(reference);
  const hyp = words(hypothesis);
  const rows = ref.length + 1;
  const cols = hyp.length + 1;
  const distance: number[][] = Array.from({ length: rows }, () => new Array<number>(cols).fill(0));

  for (let i = 0; i < rows; i += 1) distance[i][0] = i;
  for (let j = 0; j < cols; j += 1) distance[0][j] = j;

  for (let i = 1; i < rows; i += 1) {
    for (let j = 1; j < cols; j += 1) {
      const cost = ref[i - 1] === hyp[j - 1] ? 0 : 1;
      distance[i][j] = Math.min(
        distance[i - 1][j] + 1,
        distance[i][j - 1] + 1,
        distance[i - 1][j - 1] + cost
      );
    }
  }

  let i = ref.length;
  let j = hyp.length;
  let substitutions = 0;
  let deletions = 0;
  let insertions = 0;

  while (i > 0 || j > 0) {
    if (i > 0 && j > 0 && ref[i - 1] === hyp[j - 1] && distance[i][j] === distance[i - 1][j - 1]) {
      i -= 1;
      j -= 1;
      continue;
    }
    if (i > 0 && j > 0 && distance[i][j] === distance[i - 1][j - 1] + 1) {
      substitutions += 1;
      i -= 1;
      j -= 1;
      continue;
    }
    if (i > 0 && distance[i][j] === distance[i - 1][j] + 1) {
      deletions += 1;
      i -= 1;
      continue;
    }
    if (j > 0 && distance[i][j] === distance[i][j - 1] + 1) {
      insertions += 1;
      j -= 1;
      continue;
    }
    // Só se chega aqui com matriz inconsistente; não deixar ciclo infinito.
    if (i > 0) {
      deletions += 1;
      i -= 1;
    } else {
      insertions += 1;
      j -= 1;
    }
  }

  const errors = substitutions + deletions + insertions;
  return {
    wer: ref.length === 0 ? (errors === 0 ? 0 : 1) : errors / ref.length,
    substitutions,
    deletions,
    insertions,
    errors,
    words: ref.length,
    correct: ref.length - substitutions - deletions,
  };
}
