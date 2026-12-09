# THIRD-PARTY NOTICES

## Handy — https://github.com/cjpais/Handy
- Licença: **MIT** (texto completo em `licenses/handy-LICENSE`).
- Uso no ClearClass: referência/base para captura de áudio (`cpal`), VAD (`vad-rs`/Silero),
  resampling (`rubato`) e execução de modelos GGUF (`transcribe-cpp`).
- Todo o ficheiro copiado ou adaptado leva no topo:
  `Origem: cjpais/Handy @ <commit> · MIT · modificado por ClearClass AI`.
- Modelos GGUF/ONNX **não** são cobertos pela licença MIT do Handy: cada um mantém a sua,
  registada em `models/<pasta>/README.md` com origem, hash e data.

## Modelos
Ver `models/whisper-pt-pt/README.md` e `models/tts-pt-pt/README.md`.
Nenhum peso é descarregado automaticamente pela aplicação.

> Referência medida em 2026-11-25: `cjpais/Handy` @ `1f2e9ea944d102bb6970646653cd4f5679805261` (main).

## whisper.cpp (ggml-org/whisper.cpp, MIT)
Motor de reconhecimento local. Vendorizado em `engines/whisper.cpp` no commit `868e555`, compilado com Metal.
Compilado apenas como bibliotecas estáticas; não é distribuído código modificado.
Licença: `licenses/whisper.cpp-LICENSE`.

## Silero VAD (MIT)
Modelo `ggml-silero-v5.1.2.bin` convertido para GGML, usado para segmentação de fala.
Ficheiro: `models/whisper-pt-pt/ggml-silero-v5.1.2.bin`. Licença MIT (snakers4/silero-vad).

## Modelos Whisper (MIT)
`ggml-small-q5_1.bin` (motor por omissão), `ggml-small.bin`, `ggml-base.bin` — pesos multilingual de OpenAI,
distribuídos em ggml-org/whisper.cpp. Uso local, sem chamadas de rede em runtime.
