import { describe, expect, test } from "bun:test";
import { autoSpeechBlockedReason } from "./privacy";

const LOCAL = "Demonstração (guião PT-PT)";
const REMOTE = "Reconhecimento do navegador (não local)";

describe("gate da fala automática", () => {
  test("bloqueia quando o motor ativo não é local", () => {
    const reason = autoSpeechBlockedReason({ providerLabel: REMOTE, runsLocally: false, listening: true });
    expect(reason).toContain("Bloqueado");
    expect(reason).toContain(REMOTE);
    expect(reason).toContain("motor local");
  });

  test("a razão de privacidade vem antes de 'ainda não está a ouvir'", () => {
    const reason = autoSpeechBlockedReason({ providerLabel: REMOTE, runsLocally: false, listening: false });
    expect(reason).toContain("Bloqueado");
    expect(reason).not.toContain("Inicia o reconhecimento");
  });

  test("pede um motor quando nenhum foi escolhido", () => {
    expect(autoSpeechBlockedReason({ providerLabel: null, runsLocally: false, listening: false })).toContain(
      "Escolhe um motor"
    );
  });

  test("pede para começar a ouvir com motor local parado", () => {
    expect(autoSpeechBlockedReason({ providerLabel: LOCAL, runsLocally: true, listening: false })).toContain(
      "Inicia o reconhecimento"
    );
  });

  test("permite com motor local a ouvir", () => {
    expect(autoSpeechBlockedReason({ providerLabel: LOCAL, runsLocally: true, listening: true })).toBeNull();
  });
});
