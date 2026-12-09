/**
 * Buffer de jitter limitado para áudio contínuo pela rede local.
 *
 * Regras que evitam acumulação de latência:
 * - espera no máximo `targetMs` por um pacote em falta antes de assumir perda;
 * - se o áudio em fila passar de `capacityMs`, descarta o mais antigo até voltar
 *   ao alvo — o atraso nunca cresce sem limite;
 * - pacotes atrasados, duplicados e perdas ficam contabilizados.
 *
 * O buffer trabalha já à taxa de saída (16 kHz): o caller reamostra cada pacote
 * antes de o empurrar.
 */

export interface JitterBufferOptions {
  sampleRate: number;
  /** Espera por um pacote em falta antes de o declarar perdido. */
  targetMs?: number;
  /** Teto absoluto de áudio em fila. */
  capacityMs?: number;
}

export interface JitterPushResult {
  /** Pacotes prontos a entregar, por ordem de sequência. */
  ready: Int16Array[];
  /** Pacotes declarados perdidos neste passo (buraco na sequência). */
  lost: number;
}

export interface JitterStats {
  queuedMs: number;
  packetsReceived: number;
  packetsLost: number;
  packetsLate: number;
  packetsDuplicate: number;
  overflows: number;
  jitterMs: number;
  lossPercent: number;
  targetMs: number;
  capacityMs: number;
}

interface Pending {
  pcm: Int16Array;
  arrivalMs: number;
}

const DEFAULT_TARGET_MS = 90;
const DEFAULT_CAPACITY_MS = 240;

export class JitterBuffer {
  private readonly sampleRate: number;
  private readonly targetMs: number;
  private readonly capacityMs: number;
  private readonly pending = new Map<number, Pending>();
  private readonly seen = new Set<number>();
  private nextSeq: number | null = null;
  private highestSeq = -1;
  private baseSeq: number | null = null;
  private baseArrivalMs = 0;
  private jitter = 0;
  private counters = {
    packetsReceived: 0,
    packetsLost: 0,
    packetsLate: 0,
    packetsDuplicate: 0,
    overflows: 0,
  };

  constructor(options: JitterBufferOptions) {
    if (!Number.isFinite(options.sampleRate) || options.sampleRate <= 0) {
      throw new Error("JitterBuffer precisa de uma taxa de amostragem positiva.");
    }
    this.sampleRate = options.sampleRate;
    this.targetMs = options.targetMs ?? DEFAULT_TARGET_MS;
    this.capacityMs = Math.max(this.targetMs * 2, options.capacityMs ?? DEFAULT_CAPACITY_MS);
  }

  get queuedMs(): number {
    let frames = 0;
    for (const entry of this.pending.values()) frames += entry.pcm.length;
    return (frames / this.sampleRate) * 1000;
  }

  push(seq: number, pcm: Int16Array, arrivalMs: number): JitterPushResult {
    if (!Number.isInteger(seq) || seq < 0) return { ready: [], lost: 0 };
    this.counters.packetsReceived += 1;

    if (this.baseSeq === null) {
      this.baseSeq = seq;
      this.baseArrivalMs = arrivalMs;
    } else {
      // RFC 3550 simplificado: desvio do instante esperado, suavizado.
      const expected = this.baseArrivalMs + ((seq - this.baseSeq) * pcm.length * 1000) / this.sampleRate;
      const deviation = Math.abs(arrivalMs - expected);
      this.jitter += (deviation - this.jitter) / 16;
    }

    if (this.nextSeq !== null && seq < this.nextSeq) {
      if (this.seen.has(seq)) this.counters.packetsDuplicate += 1;
      else this.counters.packetsLate += 1;
      this.seen.add(seq);
      this.trimSeen();
      return { ready: [], lost: 0 };
    }

    if (this.pending.has(seq) || this.seen.has(seq)) {
      this.counters.packetsDuplicate += 1;
      this.seen.add(seq);
      this.trimSeen();
      return { ready: [], lost: 0 };
    }

    this.seen.add(seq);
    this.trimSeen();
    this.pending.set(seq, { pcm, arrivalMs });
    this.highestSeq = Math.max(this.highestSeq, seq);

    if (this.nextSeq === null) this.nextSeq = seq;
    return this.drain(arrivalMs);
  }

  /** Avança o tempo sem novo pacote: fecha buracos cujo prazo já passou. */
  tick(nowMs: number): JitterPushResult {
    return this.drain(nowMs);
  }

  stats(): JitterStats {
    const { packetsReceived, packetsLost, packetsLate, packetsDuplicate, overflows } = this.counters;
    const lossBase = packetsReceived + packetsLost;
    return {
      queuedMs: Math.round(this.queuedMs * 10) / 10,
      packetsReceived,
      packetsLost,
      packetsLate,
      packetsDuplicate,
      overflows,
      jitterMs: Math.round(this.jitter * 10) / 10,
      targetMs: this.targetMs,
      capacityMs: this.capacityMs,
      lossPercent: lossBase > 0 ? Math.round((packetsLost / lossBase) * 1000) / 10 : 0,
    };
  }

  reset(): void {
    this.pending.clear();
    this.seen.clear();
    this.nextSeq = null;
    this.highestSeq = -1;
    this.baseSeq = null;
    this.baseArrivalMs = 0;
    this.jitter = 0;
    this.counters = {
      packetsReceived: 0,
      packetsLost: 0,
      packetsLate: 0,
      packetsDuplicate: 0,
      overflows: 0,
    };
  }

  private drain(nowMs: number): JitterPushResult {
    const ready: Int16Array[] = [];
    let lost = 0;

    while (this.nextSeq !== null) {
      const exact = this.pending.get(this.nextSeq);
      if (exact) {
        this.pending.delete(this.nextSeq);
        ready.push(exact.pcm);
        this.nextSeq += 1;
        continue;
      }
      if (this.pending.size === 0) break;

      let smallest = Number.POSITIVE_INFINITY;
      let oldestArrival = nowMs;
      for (const [seq, entry] of this.pending) {
        if (seq < smallest) {
          smallest = seq;
          oldestArrival = entry.arrivalMs;
        }
      }
      if (smallest < this.nextSeq) {
        this.pending.delete(smallest);
        continue;
      }
      if (nowMs - oldestArrival < this.targetMs) break;

      lost += smallest - this.nextSeq;
      this.counters.packetsLost += smallest - this.nextSeq;
      this.nextSeq = smallest;
    }

    this.enforceCapacity();
    return { ready, lost };
  }

  /** Mantém o atraso limitado: nunca deixa a fila crescer indefinidamente. */
  private enforceCapacity(): void {
    if (this.nextSeq === null) return;
    while (this.queuedMs > this.capacityMs && this.pending.size > 0) {
      let smallest = Number.POSITIVE_INFINITY;
      for (const seq of this.pending.keys()) smallest = Math.min(smallest, seq);
      this.pending.delete(smallest);
      this.counters.overflows += 1;
      if (smallest >= this.nextSeq) {
        const skipped = smallest - this.nextSeq;
        this.counters.packetsLost += skipped;
        this.nextSeq = smallest + 1;
      }
    }
  }

  private trimSeen(): void {
    if (this.seen.size <= 8192) return;
    this.seen.clear();
    if (this.nextSeq !== null) this.seen.add(this.nextSeq - 1);
  }
}
