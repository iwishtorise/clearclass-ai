import { describe, expect, test } from "bun:test";
import { EnergyVad } from "./vad";

describe("EnergyVad", () => {
  test("abre com fala e fecha após hangover", () => {
    const vad = new EnergyVad({ threshold: 0.1, hangoverMs: 300, minSpeechMs: 100 });

    expect(vad.push(0.02, 0)).toBeNull();
    expect(vad.push(0.4, 100)).toBe("speech-start");
    expect(vad.push(0.5, 200)).toBeNull();
    expect(vad.push(0.01, 300)).toBeNull();
    expect(vad.push(0.01, 700)).toBe("speech-end");
    expect(vad.isSpeaking).toBe(false);
  });

  test("não fecha segmentos mais curtos que o mínimo", () => {
    const vad = new EnergyVad({ threshold: 0.1, hangoverMs: 200, minSpeechMs: 500 });
    vad.push(0.5, 0);
    vad.push(0.01, 50);
    expect(vad.push(0.01, 400)).toBeNull();
    expect(vad.isSpeaking).toBe(false);
  });

  test("reset limpa o estado", () => {
    const vad = new EnergyVad();
    vad.push(0.5, 0);
    vad.reset();
    expect(vad.isSpeaking).toBe(false);
    expect(vad.push(0.5, 10)).toBe("speech-start");
  });
});
