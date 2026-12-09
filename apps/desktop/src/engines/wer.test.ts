import { describe, expect, test } from "bun:test";
import { wordErrorRate, words } from "./wer";

describe("WER", () => {
  test("normaliza acentos e pontuação", () => {
    expect(words("A chave primária, não?")).toEqual(["a", "chave", "primaria", "nao"]);
  });

  test("transcrição perfeita dá 0 e nenhum erro", () => {
    const result = wordErrorRate("as bases de dados relacionais", "As bases de dados relacionais.");
    expect(result.wer).toBe(0);
    expect(result).toMatchObject({ substitutions: 0, deletions: 0, insertions: 0, errors: 0, words: 5 });
  });

  test("conta substituições", () => {
    const result = wordErrorRate("a b c", "a x y");
    expect(result).toMatchObject({ substitutions: 2, deletions: 0, insertions: 0, errors: 2, words: 3 });
    expect(result.wer).toBeCloseTo(2 / 3, 10);
  });

  test("conta eliminações (referência tem palavras a mais)", () => {
    const result = wordErrorRate("a b c d", "a b c");
    expect(result).toMatchObject({ substitutions: 0, deletions: 1, insertions: 0, errors: 1 });
    expect(result.wer).toBeCloseTo(0.25, 10);
  });

  test("conta inserções (hipótese tem palavras a mais)", () => {
    const result = wordErrorRate("a b", "a b c d");
    expect(result).toMatchObject({ substitutions: 0, deletions: 0, insertions: 2, errors: 2 });
    expect(result.wer).toBeCloseTo(1, 10);
  });

  test("soma mista e total de erros coerente", () => {
    const result = wordErrorRate("as bases de dados relacionais", "as base de dados");
    expect(result.errors).toBe(result.substitutions + result.deletions + result.insertions);
    expect(result.words).toBe(5);
    expect(result.wer).toBeCloseTo(result.errors / 5, 10);
  });

  test("referência vazia não divide por zero", () => {
    expect(wordErrorRate("", "").wer).toBe(0);
    expect(wordErrorRate("", "qualquer coisa").wer).toBe(1);
  });
  test("loop preserva corretas e contabiliza inserções acima de 100%", () => {
    const r = wordErrorRate("bom dia", "bom dia que e o que e o que e o");
    expect(r.correct).toBe(2);
    expect(r.substitutions).toBe(0);
    expect(r.deletions).toBe(0);
    expect(r.insertions).toBe(9);
    expect(r.wer).toBe(4.5);
  });
});
