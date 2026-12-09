interface QueueItem {
  id: string;
  text: string;
}

/** Finais em ordem de chegada. Nunca elimina silenciosamente texto pendente. */
export class SpeechQueue {
  private items: QueueItem[] = [];
  private seen = new Set<string>();
  private readonly maxPending?: number;
  private dropped = 0;

  /** maxPending fica apenas como telemetria opcional; a fila não descarta itens. */
  constructor(maxPending?: number) { this.maxPending = maxPending; }

  get size(): number {
    return this.items.length;
  }

  get capacityHint(): number | undefined { return this.maxPending; }
  get droppedCount(): number { return this.dropped; }

  enqueue(id: string, text: string): boolean {
    const clean = text.trim();
    if (!clean) return false;
    if (this.seen.has(id)) return false;
    this.seen.add(id);
    this.items.push({ id, text: clean });
    return true;
  }

  dequeue(): string | null {
    return this.items.shift()?.text ?? null;
  }

  clear(): void {
    this.items = [];
    this.seen.clear();
    this.dropped = 0;
  }
}
