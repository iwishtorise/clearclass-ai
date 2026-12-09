import type { TranscriptSegment } from "@shared/types";

/** Hipótese crua vinda de um motor ASR (parcial ou final). */
export interface RawHypothesis {
  text: string;
  confidence: number;
  startedAtMs: number;
  endedAtMs: number;
}

export interface SegmentOptions {
  /** Abaixo disto, o segmento é descartado (regra 5: nunca inventar). */
  minConfidence: number;
  maxChars: number;
}

const DEFAULTS: SegmentOptions = { minConfidence: 0.45, maxChars: 220 };
const TERMINAL = /[.!?…]$/;

export function normalizePt(text: string): string {
  return text
    .replace(/\s+/g, " ")
    .replace(/\s+([,.;:!?…])/g, "$1")
    .trim();
}

/** Repetições em loop e texto degenerado são alucinação do modelo, não fala. */
export function isHallucination(text: string): boolean {
  const clean = text.replace(/[^\p{L}\p{N}\s]/gu, " ").trim();
  if (clean.length < 2) return true;
  const words = clean.toLowerCase().split(/\s+/);
  if (words.length >= 8) {
    const counts = new Map<string, number>();
    for (const word of words) counts.set(word, (counts.get(word) ?? 0) + 1);
    const top = Math.max(...counts.values());
    if (top / words.length > 0.6) return true;
  }
  // Whisper também pode repetir uma expressão de 2–6 palavras até preencher
  // quase todo o segmento, mesmo quando nenhuma palavra isolada domina.
  if (words.length >= 12) {
    for (let width = 2; width <= 6; width++) {
      for (let start = 0; start + width * 3 <= words.length; start++) {
        const phrase = words.slice(start, start + width).join(" ");
        let repeats = 1;
        while (start + (repeats + 1) * width <= words.length &&
          words.slice(start + repeats * width, start + (repeats + 1) * width).join(" ") === phrase) {
          repeats++;
        }
        if (repeats >= 3 && repeats * width / words.length >= 0.65) return true;
      }
    }
  }
  return /(.)\1{9,}/u.test(clean);
}

export function ensureTerminalPunctuation(text: string): string {
  return TERMINAL.test(text) ? text : `${text}.`;
}

/**
 * Confirma um segmento. Devolve `null` quando não há fala utilizável — melhor
 * perder uma frase do que mostrar/reproduzir palavras inventadas.
 */
export function finalizeSegment(
  raw: RawHypothesis,
  options: Partial<SegmentOptions> = {}
): TranscriptSegment | null {
  const { minConfidence, maxChars } = { ...DEFAULTS, ...options };
  const text = normalizePt(raw.text);
  if (!text) return null;
  if (!Number.isFinite(raw.confidence) || raw.confidence < minConfidence) return null;
  if (isHallucination(text)) return null;
  // Whisper rotula ruído de fundo como som: "[MÚSICA]", "(aplausos)". Não é fala.
  if (/^[\[(].*[\])]$/.test(text)) return null;

  const clipped =
    text.length > maxChars ? text.slice(0, maxChars).replace(/[,;:\s]+\S*$/, "").trim() : text;

  return {
    id: `${Math.round(raw.startedAtMs)}-${Math.round(raw.endedAtMs)}`,
    text: ensureTerminalPunctuation(clipped),
    confidence: Math.min(1, Math.max(0, raw.confidence)),
    startedAtMs: raw.startedAtMs,
    endedAtMs: raw.endedAtMs,
    isFinal: true,
  };
}

/** Texto provisório para o ecrã; nunca é enviado ao TTS nem contado como transcrição. */
export function partialSegment(
  raw: RawHypothesis
): TranscriptSegment {
  return {
    id: `partial-${Math.round(raw.startedAtMs)}`,
    text: normalizePt(raw.text),
    confidence: Math.min(1, Math.max(0, raw.confidence)),
    startedAtMs: raw.startedAtMs,
    endedAtMs: raw.endedAtMs,
    isFinal: false,
  };
}
