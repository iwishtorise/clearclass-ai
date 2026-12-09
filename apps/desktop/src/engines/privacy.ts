export interface SpeechGateInput {
  /** Nome do motor ASR ativo, ou null se nenhum foi escolhido. */
  providerLabel: string | null;
  /** false = o áudio pode sair do dispositivo (ex.: reconhecimento do navegador). */
  runsLocally: boolean;
  listening: boolean;
}

/**
 * Decide se a fala automática pode arrancar.
 *
 * Regra única, igual no desktop e no iOS: se o motor ASR ativo pode enviar
 * áudio para fora do dispositivo, a voz automática fica bloqueada — o áudio do
 * professor nunca deve sair daqui para os servidores de um fornecedor.
 *
 * A ordem importa: a razão de privacidade vem primeiro, para o utilizador saber
 * logo que o motor escolhido é o problema (e não “carregar em começar”).
 * Devolve null quando é permitido, ou a razão a mostrar na interface.
 */
export function autoSpeechBlockedReason(input: SpeechGateInput): string | null {
  if (!input.providerLabel) {
    return "Escolhe um motor de reconhecimento para ativar a fala automática.";
  }
  if (!input.runsLocally) {
    return `Bloqueado: o motor «${input.providerLabel}» pode enviar o áudio para servidores externos. A fala automática só liga com um motor local.`;
  }
  if (!input.listening) {
    return "Inicia o reconhecimento local para ativar a fala automática.";
  }
  return null;
}
