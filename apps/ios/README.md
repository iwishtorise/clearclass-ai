# ClearClass AI — iOS

SwiftUI + `AVFoundation` + Apple Speech, núcleo em `ClearClassCore` (Swift Package).

O target nativo é `apps/ios/ClearClass.xcodeproj` (não apenas o package). O reconhecimento está configurado para `pt-PT` e falha fechado quando o modelo on-device não está disponível; não há fallback remoto silencioso. A sessão usa `.playAndRecord`/`.voiceChat` para manter captura e fala em simultâneo. A voz TTS é `AVSpeechSynthesizer` com `pt-PT`, e o ecrã regista primeiro partial, início real da síntese e voz/identifier selecionados.

## Estrutura
```
apps/ios/
├── ClearClass/            # app SwiftUI (ContentView, App, Info.plist)
├── ClearClassCore/        # motor: NoiseGenerator, MicrophoneMeter, Policy (gerado)
└── project.yml            # projeto XcodeGen
```

## Verificar
```bash
xcodebuild -project ClearClass.xcodeproj -scheme ClearClass -destination 'generic/platform=iOS' build
```

Na máquina de desenvolvimento, a verificação Swift nativa (`xcrun swiftc -typecheck`, target `arm64-apple-ios17.0`) passa. A compilação Xcode fica bloqueada enquanto o Xcode não tiver uma plataforma/destino iOS elegível instalado; `xcodebuild -showdestinations` reporta `iOS 17.5 is not installed`. Não foi feita instalação no iPhone porque nenhum iPhone está ligado/disponível.

## Restrições do iOS já tratadas no código
- `AVAudioSession` `.playAndRecord` + `.voiceChat`: captura e TTS podem permanecer ativos em full-duplex.
- Microfone e reconhecimento pedem permissões explícitas no `Info.plist` (`NSMicrophoneUsageDescription` e `NSSpeechRecognitionUsageDescription`).
- Reconhecimento on-device PT-PT é obrigatório (`requiresOnDeviceRecognition = true`).
- Sem rampas nativas de volume no `AVAudioPlayerNode` → fades em passos de 20 ms.
- Volume e ducking vêm de `Policy.generated.swift` (fonte: `shared/policy.json`).
