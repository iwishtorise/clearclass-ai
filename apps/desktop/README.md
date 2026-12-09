# ClearClass AI — desktop

Tauri 2 + React 18 + TypeScript. A UI corre em qualquer browser (`bun run dev`) e é a mesma webview da app nativa.

## Fase 1 — o que já funciona
- 4 perfis de ruído (branco, rosa, castanho, ambiente) gerados no cliente.
- Cadeia `fonte → filtro → volume (≤40%) → ducking → fade/mute → limiter`.
- Fade-in/out, silêncio imediato, teste de ducking, medidores de entrada e saída.
- Escolha de microfone/saída e captura local (nunca ligada à saída — sem realimentação).

## Comandos
```bash
bun install
node ../scripts/gen-policy.mjs   # ou: bun run gen:policy na raiz
bun run dev
bun run typecheck
bun run build
```

## Notas
- `src/generated/policy.ts` é **gerado**; não editar à mão (a fonte é `shared/policy.json`).
- O motor está no webview (Web Audio) para o MVP correr já e ser testável. A migração para CPAL/Rust entra na Fase 2, mantendo os mesmos parâmetros de política.
- `src-tauri/` já está configurado (`bun run tauri dev`) mas **não foi compilado** neste Mac: falta `rustup` + Xcode CLT.
