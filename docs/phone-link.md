# iPhone como microfone Wi-Fi

O iPhone 13 Pro capta a voz e envia-a por Wi-Fi para o MacBook Air M1. O Mac faz
**todo** o processamento: DSP, Silero VAD, Whisper.cpp com Metal e a transcrição
na interface. Não há serviços externos, nem gravações em disco, nem áudio a sair
da rede local.

```
iPhone 13 Pro (AVAudioEngine)
   │  PCM 16 bits mono, pacotes de 40 ms com seq + timestamp
   │  WebSocket ws://<IP-privado-do-Mac>:8791/phone?token=…
   ▼
phone-link.ts (servidor LAN, token, jitter buffer limitado)
   │  PCM 16 kHz no stdin
   ▼
asr-sidecar (o mesmo) → DSP → Silero VAD → Whisper.cpp + Metal
   ▼
bridge.ts (127.0.0.1:8790) → interface: texto, RMS, pico, SNR, perdas
```

## Porque não há um segundo motor ASR

O servidor Wi-Fi não transcreve: entrega o áudio ao sidecar que já existe, através
de um novo modo `--stream-stdin`. O modo microfone (`AVAudioEngine` local), o
`--from-file` do benchmark e a fila FIFO de finais continuam exatamente iguais.
O único código novo no motor é a leitura de PCM do stdin.

## Arrancar

```bash
bun run asr                     # ponte + sidecar (127.0.0.1:8790)
bun run dev                     # interface em http://127.0.0.1:5273
```

1. Na interface, em **Microfone e saída**, escolhe **iPhone 13 Pro (Wi-Fi)**.
2. Carrega em **Ligar servidor**. Aparecem o endereço (`ws://192.168.x.x:8791`) e
   um token aleatório gerado a cada arranque.
3. No iPhone: `cd apps/ios && xcodegen generate && open ClearClass.xcodeproj`,
   instala no telemóvel, preenche IP, porta (8791) e token, e carrega em
   **Ligar ao Mac**.
4. Em **Transcrição em direto** escolhe o motor *Whisper local* e **Começar a ouvir**.

O servidor só existe enquanto a interface estiver ligada à ponte; o botão
**Parar captação** corta o sidecar imediatamente e fecha a sessão do iPhone.

## Protocolo (v2, `shared/protocols/local-link.ts`)

| Mensagem | Sentido | Conteúdo |
|---|---|---|
| `hello` | iPhone → Mac | versão, `sessionId`, token, versão da app, aparelho, `{sampleRate, channels:1, encoding:"pcm16"}` |
| `hello.ok` | Mac → iPhone | sessão aceite, taxa de saída (16 kHz) e buffer alvo |
| `hello.error` | Mac → iPhone | token inválido, versão incompatível, hello malformado |
| binário | iPhone → Mac | cabeçalho 12 B + PCM: `seq u32`, `captureTsMs u32`, `frames u16`, `flags u16` (little-endian) |
| `ping` / `pong` | ambos | RTT sem depender de relógios iguais |
| `link.report` | iPhone → Mac | RTT, pacotes enviados, descartados |
| `link.stats` | Mac → iPhone e → interface | perda, buffer, jitter, RTT, bytes, duração |

Taxas aceites: 16, 24, 32 e 48 kHz. Tudo é reamostrado para 16 kHz (taxa do
Whisper) no Mac; 16 kHz é a predefinição e a única que evita reamostragem.

## Latência sem acumular

- Pacotes de 40 ms; o buffer de jitter espera no máximo **90 ms** por um pacote
  em falta e tem teto de **240 ms** de áudio em fila.
- Se a fila passar do teto, o mais antigo é descartado e contabilizado
  (`overflows`): o atraso não cresce ao longo da aula.
- No iPhone, se houver mais de 8 envios pendentes, o pacote novo é descartado em
  vez de enfileirado (perder áudio é melhor do que somar atraso).
- Perdas e reordenações são medidas por `seq`; duplicados e atrasados contam mas
  não são reproduzidos duas vezes.

## Segurança e privacidade

- O servidor liga-se **ao IPv4 privado** da interface (`en*` primeiro), nunca a
  `0.0.0.0`; ligações de endereços públicos são recusadas mesmo com token.
- Token aleatório por arranque, comparado em tempo constante, exigido no upgrade
  e no `hello`.
- Uma sessão de cada vez; a mais recente substitui a anterior.
- Nada é gravado: o PCM vai do WebSocket ao stdin do sidecar e é descartado.
- A app mostra um indicador vermelho permanente enquanto o microfone está ativo e
  tem um botão **Parar captação** que corta tudo de imediato.

## Limitações reais

- **Segundo plano**: `UIBackgroundModes: audio` está declarado e a sessão é
  `.playAndRecord` com `.measurement`, mas o iOS pode suspender a captura quando
  a app fica muito tempo em segundo plano. Durante a aula, mantém a app aberta.
- **Bluetooth**: a captação usa o microfone integrado; auscultadores Bluetooth
  forçariam HFP e degradariam a qualidade, por isso não são pedidos.
- **Taxa alta**: 48 kHz só faz sentido se os testes mostrarem ganho; o Whisper
  trabalha a 16 kHz.
- **Teste em hardware**: a transmissão foi validada com um emissor que replica o
  protocolo e áudio real (`bench/phone-check.ts`), não com o iPhone físico.

## Verificação reproduzível

```bash
bun run asr &                                        # ou noutra janela
bun engines/local-asr/bench/phone-check.ts --clip solo-1m-limpo
bun engines/local-asr/bench/phone-check.ts --clip solo-1m-limpo --loss 3 --jitter 20
```

O script faz de iPhone: liga-se ao servidor LAN com o token, envia o PCM do clipe
a tempo real e compara a transcrição final com a referência de `clips.json`
(WER, S/D/I), registando buffer máximo, perda e RTT. Guarda
`bench/phone-check-<clipe>.json`.
