# Arquitetura

Três camadas isoláveis: **Audio Isolation** (ANC dos Sony + ruído mascarador + limiter) → **Speech Recognition** (mic → VAD → ASR PT-PT → segmentos) → **Voice Assistant** (texto final → TTS PT-PT → mixer com ducking).

## Núcleo comum desktop/iOS
O áudio não pode ser partilhado em código entre Tauri (Rust/WebAudio) e iOS (AVFoundation), mas **as regras** podem:

| Contrato | Desktop | iOS |
|---|---|---|
| Política de volume/ducking | `apps/desktop/src/generated/policy.ts` | `ClearClassCore/Policy.generated.swift` |
| Perfis de ruído | `src/audio/noise.ts` | `NoiseProfile.swift` |
| Estados de sessão | `src/hooks/useAudioSession.ts` | `NoiseGenerator` (`@Published`) |
| Mensagens iPhone↔Mac | `shared/protocols/local-link.ts` | `PhoneMicLink.swift` |
| Buffer de jitter / perdas | `shared/protocols/jitter.ts` | (o Mac é quem bufferiza) |

Ambos derivam de `shared/policy.json`. Qualquer alteração de segurança faz-se **lá** e regenera-se.

## Grafo de áudio (desktop)
```
NoiseSource(loop 6s) → LPF → UserGain(≤40%) → DuckGain(1↔28%) → MasterGain(fade/mute)
                                                              → Limiter(-10 dB, 12:1) → Analyser → saída
```

## Entrada Wi-Fi (iPhone)
```
iPhone AVAudioEngine → PCM16 mono 40 ms (seq + ts)
   → ws://<IPv4 privado>:8791/phone?token=…   (phone-link.ts)
   → jitter buffer 90/240 ms → stdin do sidecar → DSP → Silero → Whisper
```
O servidor LAN vive no processo da ponte (`engines/local-asr/bridge.ts`) e não
transcreve nada: só entrega áudio ao sidecar existente (`--stream-stdin`). Ver
`docs/phone-link.md`.

## iOS — restrições que mudam o desenho
- **Bluetooth**: ouvir A2DP (alta qualidade) e usar o microfone ao mesmo tempo força o perfil HFP (qualidade baixa). Para captar o professor deve usar-se o **microfone do iPhone/Mac** ou aceitar HFP explicitamente.
- **Segundo plano**: só com `UIBackgroundModes: audio`; a captura contínua em background é limitada pelo sistema e tem de ser assumida como limitação.
- **Sem rampas nativas** de volume no `AVAudioPlayerNode`: fades são feitos por passos (~20 ms).
- O ducker e o teto de volume vêm de `Policy` (gerado), não de literais na app.
