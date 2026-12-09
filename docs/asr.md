# ASR — Fase 2 (português europeu)

## O que já existe (verificado)
- `apps/desktop/src/engines/vad.ts` — VAD por energia com hangover (450 ms) e duração mínima (220 ms); 3 testes.
- `apps/desktop/src/engines/segmenter.ts` — normalização PT, pontuação sem reescrever, corte em fronteira de palavra,
  deteção de alucinação (loops e repetição) e descarte por confiança < 0,45; 7 testes.
- `apps/desktop/src/engines/wer.ts` — WER por Levenshtein de palavras, com normalização de acentos; 3 testes.
- `apps/desktop/src/engines/asr/` — interface `AsrProvider`, provider de demonstração (guião PT-PT) e provider do
  navegador em `pt-PT` (marcado **não local**).
- UI: cartão "Transcrição em direto" com partial/final, confiança, duração e latência até ao texto final.
- iOS: `SpeechRecognitionEngine` (Apple Speech, `pt-PT`, `requiresOnDeviceRecognition` quando disponível).

## O que está bloqueado
O Whisper nativo exige `rustc`/`cargo` + pesos GGUF; nenhum dos dois existe nesta máquina.
Nada foi medido contra áudio real — **o WER atual é uma ferramenta, não um resultado.**

## Protocolo de medição (quando o motor nativo estiver compilado)
1. Gravar 20 min de aula real PT-PT (autorização da escola; áudio só em memória durante o teste).
2. Guardar referência manual (`reference.txt`) de 3 blocos de 2 min com sotaques/termos técnicos diferentes.
3. Correr o mesmo áudio em `WhisperLv3-EP-X` e `Qwen3-ASR-0.6B-PT`, com e sem RNNoise.
4. Medir por bloco: `wordErrorRate(reference, hypothesis)` (ver `engines/wer.ts`).
5. Medir latência: VAD start → primeiro partial, e fim de fala → segmento final. Comparar com as metas
   (VAD 50–150 ms, partial 300–800 ms, final 200–500 ms).
6. Registar tudo na nota `ClearClass AI/09 - Fase 2 · Reconhecimento PT-PT` do vault.

## Critério de escolha do modelo
Ganha o modelo com **WER mais baixo em PT-PT real** e latência parcial dentro da meta. Tamanho do modelo não decide.
