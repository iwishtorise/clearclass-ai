import type { NoiseProfile } from "@shared/types";

export interface NoiseProfileMeta {
  id: NoiseProfile;
  label: string;
  hint: string;
}

export const NOISE_PROFILES: NoiseProfileMeta[] = [
  { id: "white", label: "Branco", hint: "Energia igual em todas as frequências" },
  { id: "pink", label: "Rosa", hint: "Menos energia nos agudos" },
  { id: "brown", label: "Castanho", hint: "Grave e profundo" },
  { id: "ambient", label: "Ambiente", hint: "Textura suave de sala" },
];

const LOOP_SECONDS = 6;
const FADE_SECONDS = 0.05;

const cache = new WeakMap<BaseAudioContext, Map<NoiseProfile, AudioBuffer>>();

/** Buffer de ruído em loop, gerado uma vez por contexto e perfil. */
export function noiseBuffer(ctx: BaseAudioContext, profile: NoiseProfile): AudioBuffer {
  let perContext = cache.get(ctx);
  if (!perContext) {
    perContext = new Map();
    cache.set(ctx, perContext);
  }
  const cached = perContext.get(profile);
  if (cached) return cached;

  const buffer = build(ctx, profile);
  perContext.set(profile, buffer);
  return buffer;
}

function build(ctx: BaseAudioContext, profile: NoiseProfile): AudioBuffer {
  const rate = ctx.sampleRate;
  const length = Math.max(1, Math.floor(rate * LOOP_SECONDS));
  const buffer = ctx.createBuffer(1, length, rate);
  const out = buffer.getChannelData(0);

  if (profile === "white") {
    for (let i = 0; i < length; i += 1) out[i] = Math.random() * 2 - 1;
  } else if (profile === "pink") {
    // Paul Kellet — aproximação de -3 dB/oitava.
    let b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, b5 = 0, b6 = 0;
    for (let i = 0; i < length; i += 1) {
      const w = Math.random() * 2 - 1;
      b0 = 0.99886 * b0 + w * 0.0555179;
      b1 = 0.99332 * b1 + w * 0.0750759;
      b2 = 0.969 * b2 + w * 0.153852;
      b3 = 0.8665 * b3 + w * 0.3104856;
      b4 = 0.55 * b4 + w * 0.5329522;
      b5 = -0.7616 * b5 - w * 0.016898;
      out[i] = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362) * 0.11;
      b6 = w * 0.115926;
    }
  } else {
    // Castanho (integrador com leak) — também serve de base ao perfil ambiente,
    // que no mixer passa por um passa-baixo.
    let last = 0;
    for (let i = 0; i < length; i += 1) {
      const w = Math.random() * 2 - 1;
      last = (last + 0.02 * w) / 1.02;
      out[i] = last * 3.5;
    }
  }

  crossfadeLoop(out, Math.floor(rate * FADE_SECONDS));
  return buffer;
}

/** Suaviza o ponto de loop para evitar click ao repetir o buffer. */
function crossfadeLoop(data: Float32Array, fade: number): void {
  const n = data.length;
  const f = Math.min(fade, Math.floor(n / 4));
  for (let i = 0; i < f; i += 1) {
    const t = i / f;
    data[i] = data[i] * t + data[n - f + i] * (1 - t);
  }
}
