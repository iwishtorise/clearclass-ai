# ClearClass AI


> Estado: em desenvolvimento ativo (Fase 1). Repositório privado até à limpeza do histórico e auditoria final de segredos; depois será público como `clearclass-ai`.

Assistência auditiva local para acompanhar aulas: mascaramento sonoro (branco/rosa/castanho/ambiente), reconhecimento de fala PT-PT e voz sintetizada, com **ducking** automático.

Duas apps, um núcleo comum:

| Alvo | Pasta | Estado |
|---|---|---|
| macOS (Tauri 2 + React + Rust) | `apps/desktop` | Fase 1 — UI + motor de áudio no webview |
| iOS (SwiftUI + AVFoundation) | `apps/ios` | Fase 1 + microfone Wi-Fi para o Mac |

## Fonte única de verdade
- `shared/policy.json` — teto de volume, ducking, fades, limiter. Gera TS e Swift:
  ```bash
  node scripts/gen-policy.mjs
  ```
- `shared/types/` — contratos TS; o equivalente Swift está em `apps/ios/ClearClassCore`.
- `shared/protocols/` — WebSocket iPhone ↔ Mac (opt-in, rede local).

## Correr o desktop
```bash
bun install
bun run gen:policy
bun run dev            # http://127.0.0.1:5273
# app nativa (requer rustup + Xcode CLT):
cd apps/desktop && bun run tauri dev
```

## Correr o iOS
```bash
cd apps/ios/ClearClassCore && swift build     # valida o núcleo em macOS
cd apps/ios && brew install xcodegen && xcodegen generate && open ClearClass.xcodeproj
```

## iPhone como microfone Wi-Fi
O iPhone capta com `AVAudioEngine` e envia PCM 16 bits mono (pacotes de 40 ms
com sequência e timestamp) por WebSocket para o Mac, na rede local. O Mac
entrega o áudio ao **mesmo** sidecar (DSP → Silero VAD → Whisper + Metal) e a
interface permite alternar entre o microfone do Mac e o do iPhone.

```bash
bun run asr            # servidor local: ponte ASR + servidor LAN do iPhone
bun run dev            # escolher «iPhone 13 Pro (Wi-Fi)» e ligar o servidor
bun run phone:check -- --clip solo-1m-limpo   # verificação ponta-a-ponta com áudio real
```
Token aleatório, servidor apenas no IPv4 privado, buffer de jitter limitado a
240 ms. Detalhes, protocolo e limitações em [`docs/phone-link.md`](docs/phone-link.md).

## Base open source
O Handy (`cjpais/Handy`, MIT) é referência para a pipeline de captura/VAD/ASR. Ver `THIRD-PARTY-NOTICES.md` e as obrigações de licença antes de copiar código.

## Segurança
Volume limitado a 40 % com limiter obrigatório, sem amplificação automática, silêncio imediato, e nenhuma gravação de aulas em disco. Ver `docs/privacy.md`.
