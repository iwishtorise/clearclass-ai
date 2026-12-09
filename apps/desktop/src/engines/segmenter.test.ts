import { describe, expect, test } from "bun:test";
import {
  ensureTerminalPunctuation,
  finalizeSegment,
  isHallucination,
  normalizePt,
} from "./segmenter";

describe("segmenter", () => {
  test("normaliza espaços e pontuação", () => {
    expect(normalizePt("  hoje   vamos  estudar .  ")).toBe("hoje vamos estudar.");
  });

  test("descarta confiança baixa em vez de inventar", () => {
    const segment = finalizeSegment({
      text: "bases de dados relacionais",
      confidence: 0.2,
      startedAtMs: 0,
      endedAtMs: 1000,
    });
    expect(segment).toBeNull();
  });

  test("deteta loop de alucinação", () => {
    expect(isHallucination("obrigado obrigado obrigado obrigado obrigado obrigado obrigado obrigado")).toBe(true);
    expect(isHallucination("O que é o que é o que é o que é o que é o que é o que é o que é o que é")).toBe(true);
    expect(isHallucination("a chave primária identifica o registo")).toBe(false);
  });

  test("fecha a frase com pontuação sem reescrever o conteúdo", () => {
    const segment = finalizeSegment({
      text: "a chave primária identifica cada registo",
      confidence: 0.9,
      startedAtMs: 10,
      endedAtMs: 900,
    });
    expect(segment?.text).toBe("a chave primária identifica cada registo.");
    expect(segment?.isFinal).toBe(true);
  });

  test("corta segmentos longos em fronteira de palavra", () => {
    const text = Array.from({ length: 60 }, (_, index) => `termo${index}`).join(" ");
    const segment = finalizeSegment({ text, confidence: 0.9, startedAtMs: 0, endedAtMs: 1 }, { maxChars: 40 });
    expect(segment?.text.length ?? 0).toBeLessThanOrEqual(43);
    expect(segment?.text.endsWith(".")).toBe(true);
  });

  test("não duplica pontuação terminal", () => {
    expect(ensureTerminalPunctuation("já tem ponto.")).toBe("já tem ponto.");
    expect(ensureTerminalPunctuation("abreviatura etc.")).toBe("abreviatura etc.");
  });
});

describe("ruído rotulado pelo Whisper", () => {
  test("descarta etiquetas de som entre parênteses retos", () => {
    const raw = { text: "[MÚSICA DE FUNDO]", confidence: 0.99, startedAtMs: 0, endedAtMs: 1000 };
    expect(finalizeSegment(raw)).toBeNull();
  });

  test("mantém fala normal com parênteses", () => {
    const raw = { text: "(assim) a chave primária identifica o registo", confidence: 0.9, startedAtMs: 0, endedAtMs: 2000 };
    expect(finalizeSegment(raw)?.text).toContain("chave primária");
  });
});
