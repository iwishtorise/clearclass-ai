export interface TtsVoice {
  id: string;
  label: string;
  lang: string;
}

export interface SpeakOptions {
  voiceId?: string;
  /** 0.8–2.0; 1 = velocidade normal. */
  rate?: number;
  /** 0–1, 1 = volume normal. */
  volume?: number;
}

/**
 * Síntese de voz do sistema (Web Speech API).
 *
 * No macOS as vozes PT-PT são locais; em alguns navegadores as vozes remotas
 * podem usar rede. `voices()` devolve só vozes portuguesas, com pt-PT primeiro.
 */
export class SpeechSynthesisTts {
  isSupported(): boolean {
    return typeof window !== "undefined" && "speechSynthesis" in window;
  }

  async voices(): Promise<TtsVoice[]> {
    if (!this.isSupported()) return [];
    const synth = window.speechSynthesis;
    let list = synth.getVoices();

    if (list.length === 0) {
      list = await new Promise<SpeechSynthesisVoice[]>((resolve) => {
        const timer = setTimeout(() => resolve(synth.getVoices()), 1500);
        synth.addEventListener(
          "voiceschanged",
          () => {
            clearTimeout(timer);
            resolve(synth.getVoices());
          },
          { once: true }
        );
      });
    }

    return list
      .filter((voice) => voice.lang.toLowerCase().startsWith("pt"))
      .map((voice) => ({ id: voice.voiceURI, label: `${voice.name} (${voice.lang})`, lang: voice.lang }))
      .sort((left, right) => Number(right.lang === "pt-PT") - Number(left.lang === "pt-PT"));
  }

  speak(text: string, options: SpeakOptions = {}): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      if (!this.isSupported()) {
        reject(new Error("Síntese de voz não suportada neste ambiente."));
        return;
      }
      const synth = window.speechSynthesis;
      const utterance = new SpeechSynthesisUtterance(text);
      const voice = options.voiceId
        ? synth.getVoices().find((item) => item.voiceURI === options.voiceId)
        : undefined;
      if (voice) utterance.voice = voice;
      utterance.lang = voice?.lang ?? "pt-PT";
      utterance.rate = Math.min(2, Math.max(0.8, options.rate ?? 1.15));

      utterance.onend = () => resolve();
      utterance.onerror = (event) => {
        // cancel() dispara "interrupted"/"canceled": não é falha.
        if (event.error === "interrupted" || event.error === "canceled") resolve();
        else reject(new Error(`Falha na voz: ${event.error}`));
      };

      synth.speak(utterance);
    });
  }

  cancel(): void {
    if (this.isSupported()) window.speechSynthesis.cancel();
  }
}

export { LocalTts } from "./piper";

export interface TtsEngine {
  isSupportedFunction(): boolean;
  voices(): Promise<TtsVoice[]>;
  speak(text: string, options: SpeakOptions): Promise<void>;
  cancel(): void;
  setVoice(voiceId: string): void;
  setRate(rate: number): void;
  setVolume(volume: number): void;
}
