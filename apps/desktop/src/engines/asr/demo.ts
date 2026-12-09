import type { AsrHandlers, AsrProvider } from "./index";
import { finalizeSegment, partialSegment } from "../segmenter";

const SCRIPT = [
  "Hoje vamos estudar as bases de dados relacionais.",
  "Uma tabela representa uma entidade e as suas colunas descrevem atributos.",
  "A chave primária identifica cada registo de forma única.",
  "As relações entre tabelas são definidas por chaves estrangeiras.",
  "Na próxima aula vamos escrever consultas com junções.",
];

/**
 * Fonte de demonstração: percorre um guião PT-PT em partial → final, para
 * validar a UI e a segmentação sem modelo. Não é reconhecimento de fala.
 */
export class DemoAsrProvider implements AsrProvider {
  readonly id = "demo";
  readonly label = "Demonstração (não ouve o microfone)";
  readonly runsLocally = true;
  readonly usesMicrophone = false;
  readonly description = "Simula o fluxo partial → final com um guião. Não é reconhecimento de fala.";

  private timers: ReturnType<typeof setTimeout>[] = [];
  private handlers: AsrHandlers | null = null;

  async start(handlers: AsrHandlers): Promise<void> {
    this.handlers = handlers;
    handlers.onStatus("listening");
    let delay = 400;

    for (const [index, sentence] of SCRIPT.entries()) {
      const startedAtMs = performance.now();
      const tokens = sentence.split(" ");
      let partial = "";
      for (const token of tokens) {
        const at = delay;
        this.timers.push(
          setTimeout(() => {
            partial = partial ? `${partial} ${token}` : token;
            this.handlers?.onPartial(
              partialSegment({
                text: partial,
                confidence: 0.6,
                startedAtMs,
                endedAtMs: performance.now(),
              })
            );
          }, at)
        );
        delay += 110;
      }

      const finalAt = delay + 180;
      const confidence = 0.86 + (index % 3) * 0.02;
      this.timers.push(
        setTimeout(() => {
          const endedAtMs = performance.now();
          const segment = finalizeSegment({
            text: sentence,
            confidence,
            startedAtMs,
            endedAtMs,
          });
          if (segment) this.handlers?.onFinal(segment);
        }, finalAt)
      );
      delay = finalAt + 900;
    }
  }

  stop(): void {
    this.timers.forEach((timer) => clearTimeout(timer));
    this.timers = [];
    this.handlers?.onStatus("idle");
    this.handlers = null;
  }
}
