import { describe, expect, test } from "bun:test";
import { overlapDelta, reconcileOverlap } from "./overlap";

describe("reconcileOverlap", () => {
  test("remove palavras repetidas na fronteira", () => {
    expect(reconcileOverlap("Hoje vamos estudar as bases de dados", "as bases de dados relacionais. A chave primária"))
      .toBe("Hoje vamos estudar as bases de dados relacionais. A chave primária");
  });
  test("preserva a pontuação do novo texto", () => {
    expect(reconcileOverlap("Olá, mundo.", "MUNDO. Seguimos.")).toBe("Olá, mundo. Seguimos.");
  });
  test("entrega apenas o texto ainda não consumido", () => {
    expect(overlapDelta("Hoje vamos estudar bases de dados", "bases de dados relacionais.")).toBe("relacionais.");
  });
});
