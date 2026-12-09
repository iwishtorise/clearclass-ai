/** Junta hipóteses de janelas sobrepostas sem duplicar a fronteira. */
export function reconcileOverlap(previous: string, next: string): string {
  const left = previous.trim();
  const right = next.trim();
  if (!left) return right;
  if (!right) return left;
  const a = left.split(/\s+/);
  const b = right.split(/\s+/);
  const key = (word: string) => word.toLocaleLowerCase("pt-PT").replace(/[^\p{L}\p{N}]+/gu, "");
  let overlap = 0;
  for (let size = Math.min(a.length, b.length); size > 0; size -= 1) {
    if (a.slice(-size).map(key).join(" ") === b.slice(0, size).map(key).join(" ")) { overlap = size; break; }
  }
  return `${left} ${b.slice(overlap).join(" ")}`.trim();
}

/** Texto novo que ainda não foi entregue depois de reconciliar a fronteira. */
export function overlapDelta(previous: string, next: string): string {
  const left = previous.trim();
  const right = next.trim();
  if (!left) return right;
  if (!right) return "";
  const a = left.split(/\s+/);
  const b = right.split(/\s+/);
  const key = (word: string) => word.toLocaleLowerCase("pt-PT").replace(/[^\p{L}\p{N}]+/gu, "");
  for (let size = Math.min(a.length, b.length); size > 0; size -= 1) {
    if (a.slice(-size).map(key).join(" ") === b.slice(0, size).map(key).join(" ")) return b.slice(size).join(" ");
  }
  return right;
}
