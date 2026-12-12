# ClearClass AI

> Status: Active development (Phase 1). Private repository until history cleanup and a final secret audit are complete; then it will be published as `clearclass-ai`.

Local hearing assistance for following classes: sound masking (white/pink/brown/ambient), PT-PT speech recognition and synthesized voice, with automatic **ducking**.

Two apps, one shared core:

| Target | Folder | Status |
|---|---|---|
| macOS (Tauri 2 + React + Rust) | `apps/desktop` | Phase 1 — UI + audio engine in the webview |
| iOS (SwiftUI + AVFoundation) | `apps/ios` | Phase 1 + Wi-Fi microphone for the Mac |

## Single source of truth
- `shared/policy.json` — volume ceiling, ducking, fades, limiter. Generates TS and Swift:
  ```bash
  node scripts/gen-policy.mjs
  ```
- `shared/types/` — TS contracts; the Swift equivalent is in `apps/ios/ClearClassCore`.
- `shared/protocols/` — WebSocket iPhone ↔ Mac (opt-in, local network).

## Run the desktop app
```bash
bun install
bun run gen:policy
bun run dev            # http://127.0.0.1:5273
# native app (requires rustup + Xcode CLT):
cd apps/desktop && bun run tauri dev
```

## Run the iOS app
```bash
cd apps/ios/ClearClassCore && swift build     # validates the core on macOS
cd apps/ios && brew install xcodegen && xcodegen generate && open ClearClass.xcodeproj
```

## iPhone as a Wi-Fi microphone
The iPhone captures with `AVAudioEngine` and sends 16-bit mono PCM (40 ms packets with sequence and timestamp) over WebSocket to the Mac, on the local network. The Mac feeds the audio to the **same** sidecar (DSP → Silero VAD → Whisper + Metal), and the UI can switch between the Mac microphone and the iPhone.

```bash
bun run asr            # local server: ASR bridge + iPhone LAN server
bun run dev            # select "iPhone 13 Pro (Wi-Fi)" and start the server
bun run phone:check -- --clip solo-1m-limpo   # end-to-end check with real audio
```
Random token, server on private IPv4 only, jitter buffer limited to 240 ms. Details, protocol and limitations in [`docs/phone-link.md`](docs/phone-link.md).

## Open-source foundation
Handy (`cjpais/Handy`, MIT) is the reference for the capture/VAD/ASR pipeline. See `THIRD-PARTY-NOTICES.md` and the license obligations before copying code.

## Safety
Volume limited to 40% with a mandatory limiter, no automatic amplification, instant mute, and no recording of classes to disk. See `docs/privacy.md`.
