// ClearClass AI — motor ASR 100% local (macOS / Apple Silicon)
//
// Captura o microfone com AVAudioEngine, converte para 16 kHz mono float,
// segmenta a fala com o Silero VAD do whisper.cpp e transcreve com Whisper
// multilingual em pt-PT. Nada sai da máquina: não há rede em lado nenhum.
//
// Protocolo: uma linha JSON por evento, em stdout.
//   {"event":"ready","model":...,"threads":N}
//   {"event":"status","listening":true}
//   {"event":"partial","id":...,"text":...,"audioStartMs":...,"audioEndMs":...}
//   {"event":"final","id":...,"text":...,"confidence":0.9,...}
//   {"event":"error","message":"..."}
//
// Construir: make -C engines/local-asr/sidecar

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#include "whisper.h"
#include "dsp.hpp"

#include <pthread.h>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <sstream>
#include <unordered_map>
#include <algorithm>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

static const int kSampleRate = 16000;
static const int kFrame = 512;              // 32 ms — janela do Silero VAD
static const int kPreRollFrames = 8;        // 256 ms antes do início da fala
static const int kSilenceFramesToEnd = 14;  // ~450 ms de silêncio fecha a frase
static const int kMinSpeechFrames = 4;      // ~130 ms: "sim.", "já" não se perdem
static const int kPadTailFrames = 6;        // ~190 ms depois da última fala
static const int kPartialEveryMs = 700;
// Configuração única de segmentação partilhada por microfone, --from-file e
// endpoint físico. O sweep offline pode sobrescrever apenas via --fixed-window-ms.
static const int kMaxUtteranceMs = 6000;
static const int kAdaptiveSoftLimitMs = 4500;
static const int kAdaptiveHardLimitMs = 7000;
static const int kRollingWindowMs = 10000;
static const int kRollingCadenceMs = 2000;
static const int kRollingMinMs = 4000;

static std::mutex g_outMu;
static bool g_rollingStream = false;

static std::string jsonEscape(const std::string &in) {
    std::string out;
    out.reserve(in.size() + 8);
    for (unsigned char c : in) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[7];
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out += (char)c;
                }
        }
    }
    return out;
}

static void emitLine(const std::string &json) {
    std::lock_guard<std::mutex> lock(g_outMu);
    fputs(json.c_str(), stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static void emitError(const std::string &message) {
    emitLine("{\"event\":\"error\",\"message\":\"" + jsonEscape(message) + "\"}");
}

static int64_t nowMs() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

static void emitRollingLifecycle(const char *stage, uint64_t jobId) {
    if (!g_rollingStream) return;
    emitLine("{\"event\":\"rolling_lifecycle\",\"stage\":\"" + std::string(stage) +
             "\",\"jobId\":" + std::to_string(jobId) + ",\"monoMs\":" + std::to_string(nowMs()) + "}");
}

// ---------------------------------------------------------------- áudio ---

static void writeWav(const std::string &path, const std::vector<float> &samples) {
    FILE *f = fopen(path.c_str(), "wb");
    if (f == nullptr) return;
    uint32_t dataBytes = (uint32_t)(samples.size() * sizeof(int16_t));
    uint32_t riffSize = 36 + dataBytes;
    uint16_t channels = 1, bits = 16, blockAlign = 2;
    uint32_t rate = kSampleRate, byteRate = kSampleRate * 2;
    uint32_t fmtSize = 16;
    uint16_t pcm = 1;
    fwrite("RIFF", 1, 4, f); fwrite(&riffSize, 4, 1, f); fwrite("WAVEfmt ", 1, 8, f);
    fwrite(&fmtSize, 4, 1, f); fwrite(&pcm, 2, 1, f); fwrite(&channels, 2, 1, f);
    fwrite(&rate, 4, 1, f); fwrite(&byteRate, 4, 1, f); fwrite(&blockAlign, 2, 1, f);
    fwrite(&bits, 2, 1, f); fwrite("data", 1, 4, f); fwrite(&dataBytes, 4, 1, f);
    for (float s : samples) {
        float clamped = s > 1.0f ? 1.0f : (s < -1.0f ? -1.0f : s);
        int16_t v = (int16_t)lrintf(clamped * 32767.0f);
        fwrite(&v, 2, 1, f);
    }
    fclose(f);
}

static float rmsOf(const std::vector<float> &samples) {
    if (samples.empty()) return 0.0f;
    double sum = 0.0;
    for (float s : samples) sum += (double)s * s;
    return (float)std::sqrt(sum / samples.size());
}

static std::mutex g_pendingMu;
static std::vector<float> g_pending;   // amostras 16 kHz vindas do tap
static std::atomic<bool> g_capturing{false};
static int64_t g_captureStartMs = 0;
static std::string g_continuousDumpPath;
static std::mutex g_continuousMu;
static std::vector<float> g_continuousSamples;
// Telemetria de fluxo: contabiliza PCM recebido, consumido pelo segmentador e
// ainda pendente tanto no buffer de áudio como na fila de inferência.
static std::atomic<int64_t> g_audioCapturedSamples{0};
static std::atomic<int64_t> g_audioProcessedSamples{0};
static std::atomic<int64_t> g_maxPendingAudioMs{0};

static void pushSamples(const float *data, size_t n) {
    std::lock_guard<std::mutex> lock(g_pendingMu);
    g_pending.insert(g_pending.end(), data, data + n);
    g_audioCapturedSamples.fetch_add((int64_t)n);
    const int64_t pendingMs = (int64_t)g_pending.size() * 1000 / kSampleRate;
    int64_t oldMax = g_maxPendingAudioMs.load();
    while (pendingMs > oldMax && !g_maxPendingAudioMs.compare_exchange_weak(oldMax, pendingMs)) {}
    if (!g_continuousDumpPath.empty()) {
        std::lock_guard<std::mutex> continuousLock(g_continuousMu);
        g_continuousSamples.insert(g_continuousSamples.end(), data, data + n);
    }
}

static void writeContinuousDump() {
    if (g_continuousDumpPath.empty()) return;
    std::lock_guard<std::mutex> lock(g_continuousMu);
    writeWav(g_continuousDumpPath, g_continuousSamples);
    fprintf(stderr, "[diagnostic] continuous WAV: %s (%.2fs)\n", g_continuousDumpPath.c_str(), g_continuousSamples.size() / (double)kSampleRate);
}

@interface AudioCapture : NSObject
@property(nonatomic, strong) AVAudioEngine *engine;
@property(nonatomic, strong) AVAudioConverter *converter;
@property(nonatomic, strong) AVAudioFormat *outFormat;
@end

@implementation AudioCapture

- (BOOL)startWithError:(NSString **)errorMessage {
    self.engine = [[AVAudioEngine alloc] init];
    AVAudioInputNode *input = self.engine.inputNode;
    AVAudioFormat *inputFormat = [input outputFormatForBus:0];
    if (inputFormat == nil || inputFormat.sampleRate <= 0 || inputFormat.channelCount == 0) {
        *errorMessage = @"Nenhum microfone disponível neste Mac.";
        return NO;
    }

    fprintf(stderr, "[audio] entrada: %.0f Hz, %u canais, interleaved=%d, formato=%s\n",
            inputFormat.sampleRate, (unsigned)inputFormat.channelCount,
            inputFormat.isInterleaved ? 1 : 0,
            [[inputFormat description] UTF8String] ?: "?");

    self.outFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                      sampleRate:(double)kSampleRate
                                                        channels:1
                                                     interleaved:NO];
    self.converter = [[AVAudioConverter alloc] initFromFormat:inputFormat toFormat:self.outFormat];
    if (self.converter == nil) {
        *errorMessage = @"Não foi possível preparar a conversão de áudio para 16 kHz.";
        return NO;
    }

    AudioCapture *owner = self;
    [input installTapOnBus:0
                bufferSize:1024
                    format:inputFormat
                     block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                         if (buffer.frameLength == 0) return;
                         AVAudioPCMBuffer *converted = [owner convert:buffer];
                         if (converted == nil || converted.frameLength == 0) return;
                         pushSamples(converted.floatChannelData[0], (size_t)converted.frameLength);
                         static std::atomic<long> pushed{0};
                         long total = pushed.fetch_add((long)converted.frameLength) + (long)converted.frameLength;
                         static int64_t lastLog = nowMs();
                         if (nowMs() - lastLog > 2000) {
                             fprintf(stderr, "[audio] %ld amostras 16k (%.1f s reais)\n", total, total / 16000.0);
                             lastLog = nowMs();
                         }
                     }];

    NSError *error = nil;
    [self.engine prepare];
    if (![self.engine startAndReturnError:&error]) {
        *errorMessage = [NSString stringWithFormat:@"O microfone não arrancou: %@",
                                                   error.localizedDescription ?: @"erro desconhecido"];
        return NO;
    }
    return YES;
}

- (AVAudioPCMBuffer *)convert:(AVAudioPCMBuffer *)input {
    double ratio = kSampleRate / input.format.sampleRate;
    AVAudioFrameCount capacity = (AVAudioFrameCount)(input.frameLength * ratio) + 32;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:self.outFormat frameCapacity:capacity];
    if (out == nil) return nil;

    __block BOOL supplied = NO;
    AVAudioConverterInputBlock block = ^AVAudioBuffer *(AVAudioPacketCount count, AVAudioConverterInputStatus *status) {
        if (supplied) {
            *status = AVAudioConverterInputStatus_NoDataNow;
            return nil;
        }
        supplied = YES;
        *status = AVAudioConverterInputStatus_HaveData;
        return input;
    };

    NSError *error = nil;
    AVAudioConverterOutputStatus status = [self.converter convertToBuffer:out error:&error withInputFromBlock:block];
    if (status == AVAudioConverterOutputStatus_Error) {
        fprintf(stderr, "[audio] conversao falhou: %s\n", [[error description] UTF8String] ?: "?");
        return nil;
    }
    return out;
}

- (void)stop {
    @try {
        [self.engine.inputNode removeTapOnBus:0];
    } @catch (NSException *ignored) {
    }
    [self.engine stop];
    self.engine = nil;
}

@end

// ------------------------------------------------------------ transcritor ---

struct Job {
    std::vector<float> samples;
    bool isFinal = false;
    int64_t audioStartMs = 0;
    int64_t audioEndMs = 0;
    uint64_t seq = 0;
    int64_t speechMs = 0;
    int64_t preSpeechMs = 0;
    int64_t postSpeechMs = 0;
    std::string closeReason;
};

static void dumpSegmentDiagnostics(const char *dir, const Job &job,
                                   const std::vector<float> &samples,
                                   const cc::SignalMetrics &in,
                                   const cc::SignalMetrics &out) {
    if (dir == nullptr || !job.isFinal) return;
    const std::string base = std::string(dir) + "/utt-" + std::to_string(job.seq);
    writeWav(base + ".wav", samples);
    FILE *f = fopen((base + ".json").c_str(), "wb");
    if (f == nullptr) return;
    const int64_t durationMs = (int64_t)samples.size() * 1000 / kSampleRate;
    fprintf(f, "{\"seq\":%llu,\"durationMs\":%lld,\"rmsDbfs\":%.3f,\"peakDbfs\":%.3f,\"speechMs\":%lld,\"preSpeechMs\":%lld,\"postSpeechMs\":%lld,\"audioStartMs\":%lld,\"audioEndMs\":%lld,\"closeReason\":\"%s\",\"outRmsDbfs\":%.3f}\n",
            (unsigned long long)job.seq, (long long)durationMs, in.rmsDbfs, in.peakDbfs,
            (long long)job.speechMs, (long long)job.preSpeechMs, (long long)job.postSpeechMs,
            (long long)job.audioStartMs, (long long)job.audioEndMs, job.closeReason.c_str(), out.rmsDbfs);
    fclose(f);
}

static std::mutex g_jobMu;
static std::condition_variable g_jobCv;
static std::deque<Job> g_jobs;
static std::atomic<bool> g_busy{false};   // há uma inferência a decorrer
static int g_fixedWindowMs = 0;
static bool g_adaptiveSegmentation = false;
static std::mutex g_rollingMu;
static std::string g_rollingLastHealthy;
static std::string g_rollingCommittedTranscript;
static int64_t g_rollingCommittedUntil = 0;

static std::string rollingMerge(const std::string &base, const std::string &tail) {
    if (base.empty()) return tail;
    if (tail.empty()) return base;
    if (base.find(tail) != std::string::npos) return base;
    std::vector<std::string> a, b; std::istringstream ia(base), ib(tail); std::string w;
    while (ia >> w) a.push_back(w); while (ib >> w) b.push_back(w);
    size_t best = 0;
    for (size_t n = 1; n <= std::min(a.size(), b.size()); n++) {
        bool same = true;
        for (size_t i = 0; i < n; i++) if (a[a.size()-n+i] != b[i]) { same = false; break; }
        if (same) best = n;
    }
    std::string out = base;
    for (size_t i = best; i < b.size(); i++) out += (out.empty() ? "" : " ") + b[i];
    return out;
}

static bool rollingDegenerate(const std::string &text) {
    std::istringstream in(text);
    std::vector<std::string> words; std::string word;
    while (in >> word) words.push_back(word);
    if (words.size() < 8) return false;
    std::unordered_map<std::string, int> counts;
    for (const auto &w : words) counts[w]++;
    int maxCount = 0; for (const auto &kv : counts) maxCount = std::max(maxCount, kv.second);
    return maxCount >= 6 || words.size() > 70;
}
static int g_audioCtxOverride = -1; // diagnóstico: -1 mantém a política atual
static std::string g_sessionId;
static std::atomic<int64_t> g_inferenceStartMonoMs{0};
static std::atomic<int64_t> g_inferenceEndMonoMs{0};
static std::atomic<uint64_t> g_snapshotsExecuted{0};
static std::atomic<uint64_t> g_hypothesesCompleted{0};
static std::atomic<uint64_t> g_hypothesesReconciled{0};
static std::atomic<uint64_t> g_hypothesesConsumed{0};
static std::atomic<uint64_t> g_hypothesesDropped{0};

static void emitBacklogSnapshot() {
    size_t queued = 0;
    { std::lock_guard<std::mutex> lock(g_jobMu); queued = g_jobs.size(); }
    int64_t pendingMs = 0;
    { std::lock_guard<std::mutex> lock(g_pendingMu); pendingMs = (int64_t)g_pending.size() * 1000 / kSampleRate; }
    char payload[320];
    snprintf(payload, sizeof(payload),
             "{\"event\":\"backlog\",\"audioCapturedMs\":%lld,\"audioProcessedMs\":%lld,\"pendingAudioMs\":%lld,\"queueDepth\":%zu,\"maxPendingAudioMs\":%lld}",
             (long long)(g_audioCapturedSamples.load() * 1000 / kSampleRate),
             (long long)(g_audioProcessedSamples.load() * 1000 / kSampleRate),
             (long long)pendingMs, queued, (long long)g_maxPendingAudioMs.load());
    emitLine(payload);
}

/**
 * Fila de trabalho com uma regra: um final nunca é descartado.
 * Antes, um parcial novo fazia clear() e podia apagar um final ainda não consumido —
 * era isso que fazia desaparecer frases inteiras (WER a 100 % sem erro acústico).
 */
static void pushJob(Job job) {
    const bool finalJob = job.isFinal;
    const uint64_t jobId = job.seq;
    {
        std::lock_guard<std::mutex> lock(g_jobMu);
        if (job.isFinal) {
            g_jobs.erase(std::remove_if(g_jobs.begin(), g_jobs.end(),
                                        [](const Job &pending) { return !pending.isFinal; }),
                         g_jobs.end());
            g_jobs.push_back(std::move(job));
        } else {
            const bool finalPending = std::any_of(g_jobs.begin(), g_jobs.end(),
                                                 [](const Job &pending) { return pending.isFinal; });
            if (finalPending) return;   // parcial já é obsoleto
            // Coverage-aware coalescing: nunca substituir um snapshot pendente
            // por outro cuja janela começa mais tarde. A região acústica ainda
            // não coberta tem prioridade sobre "latest snapshot wins".
            auto pending = std::find_if(g_jobs.begin(), g_jobs.end(),
                                        [](const Job &p) { return !p.isFinal; });
            if (pending == g_jobs.end()) {
                g_jobs.push_back(std::move(job));
            } else if (job.audioStartMs < pending->audioStartMs) {
                *pending = std::move(job);
            }
        }
    }
    if (finalJob) emitRollingLifecycle("final_job_enqueued", jobId);
    g_jobCv.notify_one();
}
static std::atomic<bool> g_running{true};
static std::atomic<bool> g_flushRequested{false};
static std::atomic<bool> g_flushHandled{true};

static whisper_context *g_ctx = nullptr;
static whisper_vad_context *g_vad = nullptr;
static std::atomic<uint64_t> g_seq{0};
static std::atomic<uint64_t> g_emittedFinalSeq{0};
static int g_threads = 4;
static int g_profile = 1;                 // 0 original · 1 gain · 2 denoise+gain
static bool g_compare = false;            // corre os três perfis sobre a mesma frase
static cc::AgcConfig g_agc;
static const char *kProfileNames[3] = {"original", "gain", "denoise"};

static std::string runWhisper(const std::vector<float> &input, bool isFinal, float *confidenceOut, float *noSpeechOut) {
    if (g_ctx == nullptr || input.size() < (size_t)(kSampleRate / 4)) return "";

    // O ganho é decidido pelo perfil (dsp.hpp), não aqui: assim o perfil
    // "original" é mesmo o sinal cru e a comparação é honesta.
    const std::vector<float> &samples = input;

    whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.print_progress = false;
    params.print_realtime = false;
    params.print_special = false;
    params.print_timestamps = false;
    params.translate = false;
    params.language = "pt";
    params.n_threads = g_threads;
    params.no_context = true;
    params.suppress_blank = true;
    params.temperature_inc = 0.0f;   // sem cadeia de fallback: latência previsível
    params.single_segment = false;
    // Janela de encoder: 512 ≈ 10 s. Corta o custo para ~1/3 sem perder texto em
    // frases curtas; acima de ~9 s de áudio volta ao contexto completo.
    const double seconds = samples.size() / (double)kSampleRate;
    params.audio_ctx = g_audioCtxOverride >= 0 ? g_audioCtxOverride : (seconds > 9.0 ? 0 : 512);

    if (whisper_full(g_ctx, params, samples.data(), (int)samples.size()) != 0) {
        return "";
    }

    std::string text;
    int segments = whisper_full_n_segments(g_ctx);
    float noSpeechMax = 0.0f;
    for (int i = 0; i < segments; i++) {
        const char *chunk = whisper_full_get_segment_text(g_ctx, i);
        if (chunk != nullptr) text += chunk;
        float noSpeech = whisper_full_get_segment_no_speech_prob(g_ctx, i);
        if (noSpeech > noSpeechMax) noSpeechMax = noSpeech;
    }

    // limpeza mínima: espaços duplicados e pontuação separada
    std::string clean;
    clean.reserve(text.size());
    bool lastSpace = true;
    for (char c : text) {
        if (c == ' ' || c == '\t' || c == '\n') {
            if (!lastSpace) clean += ' ';
            lastSpace = true;
        } else {
            clean += c;
            lastSpace = false;
        }
    }
    while (!clean.empty() && clean.front() == ' ') clean.erase(clean.begin());
    while (!clean.empty() && clean.back() == ' ') clean.pop_back();

    if (confidenceOut != nullptr) {
        *confidenceOut = 1.0f - noSpeechMax;
        if (*confidenceOut < 0.0f) *confidenceOut = 0.0f;
        if (*confidenceOut > 1.0f) *confidenceOut = 1.0f;
    }
    if (noSpeechOut != nullptr) *noSpeechOut = noSpeechMax;
    (void)isFinal;
    return clean;
}

/** Primeira e última palavra com texto, em ms, e quantas palavras o modelo ouviu. */
struct TokenBounds {
    int firstMs = -1;
    int lastMs = -1;
    int words = 0;
    int internalSegments = 0;
};

static TokenBounds tokenBounds() {
    TokenBounds bounds;
    const int segments = whisper_full_n_segments(g_ctx);
    bounds.internalSegments = segments;
    for (int s = 0; s < segments; s++) {
        const int tokens = whisper_full_n_tokens(g_ctx, s);
        for (int i = 0; i < tokens; i++) {
            const char *text = whisper_full_get_token_text(g_ctx, s, i);
            if (text == nullptr) continue;
            std::string piece(text);
            bool hasLetter = false;
            for (char c : piece) {
                if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (unsigned char)c >= 0x80) {
                    hasLetter = true;
                    break;
                }
            }
            if (!hasLetter) continue;
            const int t0 = (int)(whisper_full_get_token_t0(g_ctx, s, i) * 10);  // 10 ms por unidade
            const int t1 = (int)(whisper_full_get_token_t1(g_ctx, s, i) * 10);
            if (bounds.firstMs < 0) bounds.firstMs = t0;
            bounds.lastMs = t1;
            bounds.words++;
        }
    }
    return bounds;
}

static void emitResult(const char *kind, uint64_t seq, const std::string &text, int64_t startMs,
                       int64_t endMs, float confidence, float noSpeech, int64_t tookMs,
                       const cc::SignalMetrics &in, const cc::SignalMetrics &out,
                       float gainDb, bool clipped, const char *profile,
                       const TokenBounds &bounds, int64_t speechMs) {
    std::string payload = "{\"event\":\"" + std::string(kind) + "\"";
    payload += ",\"seq\":" + std::to_string(seq);
    payload += ",\"profile\":\"" + std::string(profile) + "\"";
    payload += ",\"text\":\"" + jsonEscape(text) + "\"";
    payload += ",\"audioStartMs\":" + std::to_string(startMs);
    payload += ",\"audioEndMs\":" + std::to_string(endMs);
    payload += ",\"confidence\":" + std::to_string(confidence);
    payload += ",\"noSpeechProb\":" + std::to_string(noSpeech);
    payload += ",\"inferenceMs\":" + std::to_string(tookMs);
    payload += ",\"rmsDbfs\":" + std::to_string(in.rmsDbfs);
    payload += ",\"peakDbfs\":" + std::to_string(in.peakDbfs);
    payload += ",\"snrDb\":" + std::to_string(in.snrDb);
    payload += ",\"clippedSamples\":" + std::to_string(in.clippedSamples);
    payload += ",\"outRmsDbfs\":" + std::to_string(out.rmsDbfs);
    payload += ",\"outPeakDbfs\":" + std::to_string(out.peakDbfs);
    payload += ",\"gainDb\":" + std::to_string(gainDb);
    payload += ",\"clipped\":" + std::string(clipped ? "true" : "false");
    payload += ",\"firstWordMs\":" + std::to_string(bounds.firstMs);
    payload += ",\"lastWordMs\":" + std::to_string(bounds.lastMs);
    payload += ",\"words\":" + std::to_string(bounds.words);
    payload += ",\"internalSegments\":" + std::to_string(bounds.internalSegments);
    payload += ",\"speechMs\":" + std::to_string(speechMs);
    payload += ",\"sessionId\":\"" + g_sessionId + "\"";
    payload += ",\"inferenceStartMonoMs\":" + std::to_string(g_inferenceStartMonoMs.load());
    payload += ",\"inferenceEndMonoMs\":" + std::to_string(g_inferenceEndMonoMs.load());
    payload += "}";
    emitLine(payload);
}

static void transcriberLoop() {
    // Sem isto, um processo lançado em background fica com QoS baixa e o macOS
    // limita-o aos núcleos de eficiência.
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    while (g_running.load()) {
        Job job;
        {
            std::unique_lock<std::mutex> lock(g_jobMu);
            g_jobCv.wait_for(lock, std::chrono::milliseconds(200), [] { return !g_jobs.empty() || !g_running.load(); });
            if (!g_running.load()) return;
            if (g_jobs.empty()) continue;
            job = std::move(g_jobs.front());
            g_jobs.pop_front();
        }

        if (job.isFinal) emitRollingLifecycle("final_job_dequeued", job.seq);

        if (!job.isFinal && job.seq < g_emittedFinalSeq.load()) continue;
        g_busy.store(true);
        g_inferenceStartMonoMs.store(nowMs());
        if (job.isFinal) emitRollingLifecycle("whisper_begin", job.seq);

        const cc::SignalMetrics inputMetrics = cc::measure(job.samples);
        fprintf(stderr, "[job] %.2fs audio · rms=%.1f dBFS · peak=%.1f dBFS · snr≈%.1f dB · final=%d\n",
                job.samples.size() / (double)kSampleRate, inputMetrics.rmsDbfs, inputMetrics.peakDbfs,
                inputMetrics.snrDb, job.isFinal ? 1 : 0);

        if (g_compare && job.isFinal) {
            for (int profile = 0; profile < 3; profile++) {
                cc::ProfileResult processed = cc::applyProfile(job.samples, profile, g_agc);
                const cc::SignalMetrics outMetrics = cc::measure(processed.samples);
                float confidence = 0.0f;
                float noSpeech = 0.0f;
                int64_t startedAt = nowMs();
                std::string text = runWhisper(processed.samples, true, &confidence, &noSpeech);
                int64_t tookMs = nowMs() - startedAt;
                if (getenv("CC_ASR_DUMP") != nullptr) {
                    std::string path = std::string(getenv("CC_ASR_DUMP")) + "/cmp-" + std::to_string(job.seq) +
                                       "-" + kProfileNames[profile] + ".wav";
                    writeWav(path, processed.samples);
                }
                emitResult("compare", job.seq, text, job.audioStartMs, job.audioEndMs, confidence, noSpeech,
                           tookMs, inputMetrics, outMetrics, processed.gainDb, processed.clipped,
                           kProfileNames[profile], tokenBounds(),
                           (int64_t)job.samples.size() * 1000 / kSampleRate);
            }
            g_emittedFinalSeq.store(job.seq);
            continue;
        }

        cc::ProfileResult processed = cc::applyProfile(job.samples, g_profile, g_agc);
        const cc::SignalMetrics outMetrics = cc::measure(processed.samples);
        float confidence = 0.0f;
        float noSpeech = 0.0f;
        int64_t startedAt = nowMs();
        std::string text = runWhisper(processed.samples, job.isFinal, &confidence, &noSpeech);
        int64_t tookMs = nowMs() - startedAt;
        g_inferenceEndMonoMs.store(nowMs());
        g_snapshotsExecuted.fetch_add(1);
        g_hypothesesCompleted.fetch_add(1);
        if (g_rollingStream) emitRollingLifecycle("hypothesis_created", job.seq);
        if (job.isFinal) emitRollingLifecycle("whisper_end", job.seq);

        dumpSegmentDiagnostics(getenv("CC_ASR_DUMP"), job, processed.samples, inputMetrics, outMetrics);

        g_busy.store(false);
        if (text.empty() && g_rollingStream && job.isFinal) {
            std::lock_guard<std::mutex> lock(g_rollingMu);
            emitLine("{\"event\":\"rolling_diagnostic\",\"seq\":" + std::to_string(job.seq) +
                     ",\"raw\":\"\",\"degenerate\":true,\"fallback\":\"last-healthy\",\"committedUntil\":" +
                     std::to_string(g_rollingCommittedUntil) + "}");
            text = g_rollingLastHealthy;
        }
        if (text.empty()) {
            if (g_rollingStream) {
                g_hypothesesDropped.fetch_add(1);
                emitRollingLifecycle("hypothesis_error", job.seq);
                emitRollingLifecycle("hypothesis_consumed", job.seq);
                g_hypothesesConsumed.fetch_add(1);
            }
            continue;
        }

        if (g_rollingStream) {
            if (job.isFinal) emitRollingLifecycle("reconcile_begin", job.seq);
            std::lock_guard<std::mutex> lock(g_rollingMu);
            const bool degenerate = rollingDegenerate(text);
            const std::string previousCommitted = g_rollingCommittedTranscript;
            const std::string previousHealthy = g_rollingLastHealthy;
            std::string newlyCommitted;
            std::string overlapCandidate;
            emitLine("{\"event\":\"rolling_diagnostic\",\"seq\":" + std::to_string(job.seq) +
                     ",\"raw\":\"" + jsonEscape(text) + "\",\"degenerate\":" + (degenerate ? "true" : "false") +
                     ",\"previousCommittedTranscript\":\"" + jsonEscape(previousCommitted) +
                     "\",\"stableCandidate\":\"" + jsonEscape(previousHealthy) +
                     "\",\"committedUntil\":" + std::to_string(g_rollingCommittedUntil) + "}");
            if (degenerate && !job.isFinal && !g_rollingLastHealthy.empty()) text = g_rollingLastHealthy;
            else if (!degenerate && !job.isFinal) {
                if (!job.isFinal && !g_rollingLastHealthy.empty() && text != g_rollingLastHealthy &&
                    text.find(g_rollingLastHealthy) == std::string::npos) {
                    newlyCommitted = g_rollingLastHealthy;
                    g_rollingCommittedTranscript = rollingMerge(g_rollingCommittedTranscript, g_rollingLastHealthy);
                    g_rollingCommittedUntil = std::max(g_rollingCommittedUntil, job.audioStartMs);
                }
                g_rollingLastHealthy = text;
            }
            if (job.isFinal) {
                overlapCandidate = text;
                // A última hipótese saudável pode conter uma extensão que já
                // saiu da janela rolling. Preservá-la antes da cauda terminal.
                if (!g_rollingLastHealthy.empty())
                    g_rollingCommittedTranscript = rollingMerge(g_rollingCommittedTranscript, g_rollingLastHealthy);
                g_rollingCommittedTranscript = rollingMerge(g_rollingCommittedTranscript, text);
                text = g_rollingCommittedTranscript;
                g_rollingCommittedUntil = job.audioEndMs;
            }
            emitLine("{\"event\":\"rolling_reconcile_state\",\"seq\":" + std::to_string(job.seq) +
                     ",\"healthyHypothesis\":\"" + jsonEscape(g_rollingLastHealthy) +
                     "\",\"newlyCommittedText\":\"" + jsonEscape(newlyCommitted) +
                     "\",\"committedTranscriptAfter\":\"" + jsonEscape(g_rollingCommittedTranscript) +
                     "\",\"terminalTail\":\"" + jsonEscape(job.isFinal ? text : g_rollingLastHealthy) +
                     "\",\"overlapCandidate\":\"" + jsonEscape(overlapCandidate) +
                     "\",\"overlapAccepted\":false,\"finalTranscript\":\"" + jsonEscape(job.isFinal ? text : "") + "\"}");
            if (job.isFinal) emitRollingLifecycle("reconcile_end", job.seq);
            g_hypothesesReconciled.fetch_add(1);
        }

        if (job.isFinal) emitRollingLifecycle("final_event_created", job.seq);
        emitResult(job.isFinal ? "final" : "partial", job.seq, text, job.audioStartMs, job.audioEndMs,
                   confidence, noSpeech, tookMs, inputMetrics, outMetrics, processed.gainDb, processed.clipped,
                   kProfileNames[g_profile], job.isFinal ? tokenBounds() : TokenBounds(),
                   (int64_t)job.samples.size() * 1000 / kSampleRate);

        if (job.isFinal) {
            emitRollingLifecycle("stdout_flush", job.seq);
            emitRollingLifecycle("final_acknowledged", job.seq);
        }
        if (g_rollingStream) {
            g_hypothesesConsumed.fetch_add(1);
            emitRollingLifecycle("hypothesis_consumed", job.seq);
        }

        if (job.isFinal) g_emittedFinalSeq.store(job.seq);
    }
    emitRollingLifecycle("worker_exit", 0);
}

// ------------------------------------------------------------------- VAD ---

static void vadLoop() {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    std::deque<std::vector<float>> preRoll;
    std::vector<float> utterance;
    std::deque<std::vector<float>> tailPreroll;
    bool inSpeech = false;
    int silenceFrames = 0;
    int speechFrames = 0;
    int totalFrames = 0;
    int64_t utteranceStartMs = 0;
    int64_t lastPartialMs = 0;

    std::vector<float> chunk;
    chunk.reserve(kFrame);
    int64_t lastFrameEndMs = g_captureStartMs;
    std::vector<float> signalWindow;
    std::vector<float> fixedWindow;
    std::vector<float> rollingWindow;
    int64_t rollingStartMs = 0;
    int64_t lastRollingInferenceMs = 0;
    int64_t fixedStartMs = 0;
    int64_t lastSignalMs = 0;
    int64_t lastBacklogMs = 0;
    float lastVadProbability = 0.0f;

    while (g_running.load()) {
        // Pedido de flush sem áudio novo (fim de ficheiro ou "parar"): fecha a frase em curso.
        if (g_flushRequested.load()) {
            if (g_rollingStream) emitRollingLifecycle("final_requested", 0);
            if (g_rollingStream && !rollingWindow.empty()) {
                Job job;
                job.samples = rollingWindow;
                job.isFinal = true;
                job.audioStartMs = rollingStartMs;
                job.audioEndMs = rollingStartMs + (int64_t)rollingWindow.size() * 1000 / kSampleRate;
                job.seq = ++g_seq;
                job.speechMs = (int64_t)rollingWindow.size() * 1000 / kSampleRate;
                job.closeReason = "rolling-flush";
                emitRollingLifecycle("final_job_created", job.seq);
                pushJob(std::move(job));
                rollingWindow.clear();
            }
            if (inSpeech && !utterance.empty()) {
                Job job;
                job.samples = utterance;
                job.isFinal = true;
                job.audioStartMs = utteranceStartMs;
                job.audioEndMs = lastFrameEndMs;
                job.seq = ++g_seq;
                job.speechMs = (int64_t)utterance.size() * 1000 / kSampleRate;
                job.closeReason = "flush";
                pushJob(std::move(job));
            }
            inSpeech = false;
            silenceFrames = 0;
            speechFrames = 0;
            utterance.clear();
            tailPreroll.clear();
            g_flushRequested.store(false);
            g_flushHandled.store(true);
            continue;
        }
        {
            std::unique_lock<std::mutex> lock(g_pendingMu);
            if (g_pending.size() < (size_t)kFrame) {
                lock.unlock();
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
                continue;
            }
            chunk.assign(g_pending.begin(), g_pending.begin() + kFrame);
            g_pending.erase(g_pending.begin(), g_pending.begin() + kFrame);
        }
        g_audioProcessedSamples.fetch_add(kFrame);
        if (nowMs() - lastBacklogMs >= 250) {
            lastBacklogMs = nowMs();
            size_t queued = 0;
            { std::lock_guard<std::mutex> lock(g_jobMu); queued = g_jobs.size(); }
            const int64_t capturedMs = g_audioCapturedSamples.load() * 1000 / kSampleRate;
            const int64_t processedMs = g_audioProcessedSamples.load() * 1000 / kSampleRate;
            int64_t pendingMs = 0;
            { std::lock_guard<std::mutex> lock(g_pendingMu); pendingMs = (int64_t)g_pending.size() * 1000 / kSampleRate; }
            char payload[320];
            snprintf(payload, sizeof(payload),
                     "{\"event\":\"backlog\",\"audioCapturedMs\":%lld,\"audioProcessedMs\":%lld,\"pendingAudioMs\":%lld,\"queueDepth\":%zu,\"maxPendingAudioMs\":%lld}",
                     (long long)capturedMs, (long long)processedMs, (long long)pendingMs, queued,
                     (long long)g_maxPendingAudioMs.load());
            emitLine(payload);
        }

        if (g_fixedWindowMs > 0) {
            if (fixedWindow.empty()) fixedStartMs = g_captureStartMs + (int64_t)totalFrames * kFrame * 1000 / kSampleRate;
            fixedWindow.insert(fixedWindow.end(), chunk.begin(), chunk.end());
            const int64_t durationMs = (int64_t)fixedWindow.size() * 1000 / kSampleRate;
            if (durationMs >= g_fixedWindowMs) {
                Job job;
                job.samples = std::move(fixedWindow);
                job.isFinal = true;
                job.audioStartMs = fixedStartMs;
                job.audioEndMs = fixedStartMs + durationMs;
                job.seq = ++g_seq;
                job.speechMs = durationMs;
                job.closeReason = "fixed-window";
                pushJob(std::move(job));
                fixedWindow.clear();
            }
            totalFrames++;
            continue;
        }

        if (g_rollingStream) {
            if (rollingWindow.empty()) rollingStartMs = lastFrameEndMs;
            rollingWindow.insert(rollingWindow.end(), chunk.begin(), chunk.end());
            const size_t maxSamples = (size_t)kSampleRate * kRollingWindowMs / 1000;
            if (rollingWindow.size() > maxSamples) {
                const size_t drop = rollingWindow.size() - maxSamples;
                rollingWindow.erase(rollingWindow.begin(), rollingWindow.begin() + drop);
                rollingStartMs += (int64_t)drop * 1000 / kSampleRate;
            }
            const int64_t rollingEndMs = rollingStartMs + (int64_t)rollingWindow.size() * 1000 / kSampleRate;
            if ((int64_t)rollingWindow.size() * 1000 / kSampleRate >= kRollingMinMs &&
                rollingEndMs - lastRollingInferenceMs >= kRollingCadenceMs) {
                Job job;
                job.samples = rollingWindow;
                job.isFinal = false;
                job.audioStartMs = rollingStartMs;
                job.audioEndMs = rollingEndMs;
                job.seq = ++g_seq;
                job.closeReason = "rolling-partial";
                pushJob(std::move(job));
                lastRollingInferenceMs = rollingEndMs;
            }
            totalFrames++;
            continue;
        }

        float prob = 0.0f;
        // O microfone do iPhone pode chegar muito baixo (por exemplo -64 dBFS).
        // Normalizamos apenas a cópia usada pelo VAD; as amostras originais
        // continuam intactas para o Whisper e para as métricas.
        std::vector<float> vadChunk = chunk;
        double energy = 0.0;
        float peak = 0.0f;
        for (float sample : vadChunk) {
            energy += (double)sample * sample;
            peak = std::max(peak, std::fabs(sample));
        }
        const float rms = (float)std::sqrt(energy / vadChunk.size());
        if (rms > 1e-6f) {
            float gain = std::min(100.0f, std::max(1.0f, 0.06f / rms));
            if (peak * gain > 0.95f) gain = 0.95f / peak;
            for (float &sample : vadChunk) sample *= gain;
        }
        if (g_vad != nullptr && whisper_vad_detect_speech_no_reset(g_vad, vadChunk.data(), kFrame)) {
            int n = whisper_vad_n_probs(g_vad);
            float *probs = whisper_vad_probs(g_vad);
            for (int i = 0; i < n; i++) {
                if (probs[i] > prob) prob = probs[i];
            }
        } else {
            // Sem VAD: cai para energia (RMS) para não ficar surdo.
            double sum = 0.0;
            for (float s : chunk) sum += (double)s * s;
            prob = std::sqrt(sum / chunk.size()) > 0.01 ? 0.9f : 0.0f;
        }
        lastVadProbability = prob;

        totalFrames++;
        int64_t frameEndMs = g_captureStartMs + (int64_t)((int64_t)totalFrames * kFrame * 1000 / kSampleRate);
        int64_t frameStartMs = frameEndMs - (int64_t)(kFrame * 1000 / kSampleRate);
        lastFrameEndMs = frameEndMs;

        signalWindow.insert(signalWindow.end(), chunk.begin(), chunk.end());
        if (signalWindow.size() > 16000) {
            signalWindow.erase(signalWindow.begin(), signalWindow.end() - 16000);
        }
        if (nowMs() - lastSignalMs >= 500 && signalWindow.size() >= 8000) {
            lastSignalMs = nowMs();
            const cc::SignalMetrics live = cc::measure(signalWindow);
            char payload[320];
            snprintf(payload, sizeof(payload),
                     "{\"event\":\"signal\",\"rmsDbfs\":%.1f,\"peakDbfs\":%.1f,\"snrDb\":%.1f,\"clippedSamples\":%d,\"vadProbability\":%.3f}",
                     live.rmsDbfs, live.peakDbfs, live.snrDb, live.clippedSamples, lastVadProbability);
            emitLine(payload);
        }

        if (!inSpeech) {
            preRoll.push_back(chunk);
            while ((int)preRoll.size() > kPreRollFrames) preRoll.pop_front();

            // In distant/noisy speech Silero's probability is systematically
            // lower even when speech is present. Do not make VAD a hard gate:
            // let Whisper judge the short candidate, while retaining the
            // stricter threshold for clean audio.
            const float startThreshold = 0.25f;
            if (prob > startThreshold) {
                speechFrames++;
                if (speechFrames >= 2) {
                    inSpeech = true;
                    silenceFrames = 0;
                    utterance.clear();
                    for (auto &frame : preRoll) utterance.insert(utterance.end(), frame.begin(), frame.end());
                    utteranceStartMs = frameStartMs - (int64_t)(preRoll.size() * kFrame * 1000 / kSampleRate);
                    preRoll.clear();
                    lastPartialMs = 0;
                }
            } else {
                speechFrames = 0;
            }
            continue;
        }

        utterance.insert(utterance.end(), chunk.begin(), chunk.end());

        if (prob > 0.35f) {
            silenceFrames = 0;
            tailPreroll.clear();
        } else {
            silenceFrames++;
            tailPreroll.push_back(chunk);
            while ((int)tailPreroll.size() > kPadTailFrames) tailPreroll.pop_front();
        }

        int64_t utteranceMs = (int64_t)(utterance.size() * 1000 / kSampleRate);
        const int softLimitMs = g_adaptiveSegmentation ? kAdaptiveSoftLimitMs : kMaxUtteranceMs;
        const int hardLimitMs = g_adaptiveSegmentation ? kAdaptiveHardLimitMs : kMaxUtteranceMs;
        bool tooLong = utteranceMs >= hardLimitMs;
        bool silenceEnd = silenceFrames >= kSilenceFramesToEnd;
        bool softCut = g_adaptiveSegmentation && utteranceMs >= softLimitMs && silenceEnd;
        bool tooShort = silenceEnd && utteranceMs < (int64_t)(kMinSpeechFrames * kFrame * 1000 / kSampleRate);

        bool flush = g_flushRequested.load();
        if (tooLong || softCut || (!g_adaptiveSegmentation && silenceEnd) || flush) {
            int64_t trim = (int64_t)((silenceFrames > kPadTailFrames ? kPadTailFrames : silenceFrames) * kFrame * 1000 / kSampleRate);
            int64_t endedMs = frameStartMs - trim;
            if (flush) endedMs = frameEndMs;

            if (tooShort && !flush) {
                // Fala demasiado curta para ser palavra: não inventa nada.
                inSpeech = false;
                silenceFrames = 0;
                speechFrames = 0;
                tailPreroll.clear();
                continue;
            }

            Job job;
            job.samples = utterance;
            job.isFinal = true;
            job.audioStartMs = utteranceStartMs;
            job.audioEndMs = endedMs;
            job.seq = ++g_seq;
            job.speechMs = (int64_t)std::max<size_t>(0, utterance.size() - (size_t)std::min(silenceFrames, kPadTailFrames) * kFrame) * 1000 / kSampleRate;
            job.preSpeechMs = (int64_t)preRoll.size() * kFrame * 1000 / kSampleRate;
            job.postSpeechMs = (int64_t)std::min(silenceFrames, kPadTailFrames) * kFrame * 1000 / kSampleRate;
            job.closeReason = tooLong ? (g_adaptiveSegmentation ? "hard-limit" : "max-utterance") : (softCut ? "soft-limit-vad-pause" : (flush ? "flush" : "vad-silence"));
            pushJob(std::move(job));

            inSpeech = false;
            silenceFrames = 0;
            speechFrames = 0;
            utterance.clear();
            tailPreroll.clear();
            if (flush) g_flushRequested.store(false);
            continue;
        }

        if (utteranceMs >= 1200 && (nowMs() - lastPartialMs) >= kPartialEveryMs) {
            lastPartialMs = nowMs();
            Job job;
            job.samples = utterance;
            job.isFinal = false;
            job.audioStartMs = utteranceStartMs;
            job.audioEndMs = frameEndMs;
            job.seq = ++g_seq;
            {
                std::lock_guard<std::mutex> lock(g_jobMu);
                // Só interessa o parcial mais recente.
                std::deque<Job> keep;
                for (auto &pending : g_jobs) {
                    if (pending.isFinal) keep.push_back(std::move(pending));
                }
                g_jobs = std::move(keep);
                g_jobs.push_back(std::move(job));
            }
            g_jobCv.notify_one();
        }
    }
}

/** Fecha a fila e a inferência em curso antes de sair (evita perder o último final). */
static void drainPendingWork(int flushWaitMs) {
    const int64_t drainStart = nowMs();
    while (nowMs() - drainStart < flushWaitMs) {
        bool pending = false;
        {
            std::lock_guard<std::mutex> lock(g_jobMu);
            pending = !g_jobs.empty();
        }
        if (g_flushHandled.load() && !pending && !g_busy.load()) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
}

// ------------------------------------------------------------------ main ---

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        g_sessionId = std::to_string(nowMs());
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        std::string fromFile;
        std::string profileName;
        bool streamStdin = false;
        int flushWaitMs = 20000;
        std::string modelPath;
        std::string vadPath;
        for (int i = 1; i < argc; i++) {
            std::string arg = argv[i];
            if (arg == "--model" && i + 1 < argc) modelPath = argv[++i];
            else if (arg == "--vad-model" && i + 1 < argc) vadPath = argv[++i];
            else if (arg == "--threads" && i + 1 < argc) g_threads = atoi(argv[++i]);
            else if (arg == "--from-file" && i + 1 < argc) fromFile = argv[++i];
            else if (arg == "--stream-stdin") streamStdin = true;
            else if (arg == "--profile" && i + 1 < argc) profileName = argv[++i];
            else if (arg == "--compare") g_compare = true;
            else if (arg == "--flush-wait-ms" && i + 1 < argc) flushWaitMs = atoi(argv[++i]);
            else if (arg == "--fixed-window-ms" && i + 1 < argc) g_fixedWindowMs = atoi(argv[++i]);
            else if (arg == "--adaptive-segmentation") g_adaptiveSegmentation = true;
            else if (arg == "--rolling-stream") g_rollingStream = true;
            else if (arg == "--audio-ctx" && i + 1 < argc) g_audioCtxOverride = atoi(argv[++i]);
            else if (arg == "--continuous-dump" && i + 1 < argc) g_continuousDumpPath = argv[++i];
            else if (arg == "--agc-target" && i + 1 < argc) g_agc.targetDbfs = (float)atof(argv[++i]);
            else if (arg == "--agc-max-gain" && i + 1 < argc) g_agc.maxGainDb = (float)atof(argv[++i]);
            else if (arg == "--agc-attack" && i + 1 < argc) g_agc.attackMs = (float)atof(argv[++i]);
            else if (arg == "--agc-release" && i + 1 < argc) g_agc.releaseMs = (float)atof(argv[++i]);
            else if (arg == "--peak-limit" && i + 1 < argc) g_agc.peakLimitDbfs = (float)atof(argv[++i]);
        }
        if (profileName == "original") g_profile = 0;
        else if (profileName == "gain") g_profile = 1;
        else if (profileName == "denoise") g_profile = 2;

        if (modelPath.empty()) {
            emitError("Falta --model (caminho do ggml).");
            return 2;
        }

        whisper_log_set([](ggml_log_level, const char *, void *) {}, nullptr);  // sem ruído no stdout

        whisper_context_params ctxParams = whisper_context_default_params();
        ctxParams.use_gpu = true;
        ctxParams.flash_attn = true;
        g_ctx = whisper_init_from_file_with_params(modelPath.c_str(), ctxParams);
        fprintf(stderr, "[boot] whisper init: %s\n", g_ctx ? "ok" : "falhou");
        if (g_ctx == nullptr) {
            emitError("Não consegui carregar o modelo Whisper em " + modelPath + ".");
            return 3;
        }

        fprintf(stderr, "[boot] sistema: %s\n", whisper_print_system_info());

        if (!vadPath.empty()) {
            whisper_vad_context_params vadParams = whisper_vad_default_context_params();
            vadParams.n_threads = 2;
            vadParams.use_gpu = false;
            g_vad = whisper_vad_init_from_file_with_params(vadPath.c_str(), vadParams);
            fprintf(stderr, "[boot] vad init: %s\n", g_vad ? "ok" : "falhou");
            if (g_vad == nullptr) {
                emitError("Silero VAD não carregou; a usar energia (RMS) como fallback.");
            }
        }

        {
            // Aquecimento: a primeira inferência compila os pipelines Metal (~6 s).
            std::vector<float> silence(kSampleRate / 2, 0.0f);
            int64_t t0 = nowMs();
            runWhisper(silence, false, nullptr, nullptr);
            fprintf(stderr, "[boot] warmup: %lld ms\n", (long long)(nowMs() - t0));
        }

        // Áudio contínuo vindo do servidor Wi-Fi: PCM int16 LE, 16 kHz, mono.
        // O DSP, o Silero VAD e o Whisper são exatamente os mesmos do microfone.
        if (streamStdin) {
            // A ligação Wi-Fi pode demorar a começar depois de o motor arrancar.
            // O relógio dos segmentos é alinhado com o primeiro PCM recebido.
            g_captureStartMs = 0;
            g_capturing.store(true);
            emitLine("{\"event\":\"ready\",\"model\":\"" + jsonEscape(modelPath) +
                     "\",\"threads\":" + std::to_string(g_threads) + ",\"vad\":" +
                     (g_vad != nullptr ? "true" : "false") + ",\"source\":\"stream\",\"profile\":\"" +
                     std::string(kProfileNames[g_profile]) + "\",\"agcTarget\":" +
                     std::to_string(g_agc.targetDbfs) + ",\"effectiveMaxUtteranceMs\":" + std::to_string(g_fixedWindowMs > 0 ? g_fixedWindowMs : kMaxUtteranceMs) +
                     ",\"processingMode\":\"" + (g_fixedWindowMs > 0 ? "fixed-window" : "vad-natural") + "\",\"language\":\"pt\",\"translate\":false,\"temperature\":0,\"temperatureInc\":0,\"audioCtxPolicy\":\"512<=9s;0>9s\",\"sampleRate\":16000}");
            emitLine("{\"event\":\"status\",\"listening\":true}");
            std::thread transcriber(transcriberLoop);
            std::thread vad(vadLoop);

            fprintf(stderr, "[boot] stream-stdin: à espera de PCM 16 kHz mono int16\n");
            std::vector<int16_t> chunk(1024);
            bool firstChunk = true;
            for (;;) {
                size_t got = fread(chunk.data(), sizeof(int16_t), chunk.size(), stdin);
                if (got > 0) {
                    if (firstChunk) {
                        g_captureStartMs = nowMs() - (int64_t)(got * 1000 / kSampleRate);
                        firstChunk = false;
                    }
                    std::vector<float> frame(got);
                    for (size_t i = 0; i < got; i++) frame[i] = chunk[i] / 32768.0f;
                    pushSamples(frame.data(), frame.size());
                }
                if (got < chunk.size()) break;   // EOF: o Mac fechou o stdin
            }
            fprintf(stderr, "[boot] stream-stdin: fim do áudio\n");

            g_flushHandled.store(false);
            g_flushRequested.store(true);
            drainPendingWork(flushWaitMs);
            emitBacklogSnapshot();
            g_running.store(false);
            g_jobCv.notify_all();
            transcriber.join();
            vad.join();
            writeContinuousDump();
            if (g_vad != nullptr) whisper_vad_free(g_vad);
            whisper_free(g_ctx);
            emitLine("{\"event\":\"status\",\"listening\":false}");
            emitLine("{\"event\":\"rolling_summary\",\"snapshotsExecuted\":" + std::to_string(g_snapshotsExecuted.load()) +
                     ",\"hypothesesCompleted\":" + std::to_string(g_hypothesesCompleted.load()) +
                     ",\"hypothesesReconciled\":" + std::to_string(g_hypothesesReconciled.load()) +
                     ",\"hypothesesConsumed\":" + std::to_string(g_hypothesesConsumed.load()) +
                     ",\"hypothesesDropped\":" + std::to_string(g_hypothesesDropped.load()) + "}");
            emitLine("{\"event\":\"done\"}");
            return 0;
        }

        if (!fromFile.empty()) {
            FILE *f = fopen(fromFile.c_str(), "rb");
            if (f == nullptr) {
                emitError("Não consegui abrir o ficheiro de teste: " + fromFile);
                return 6;
            }
            std::vector<int16_t> pcm;
            int16_t v;
            while (fread(&v, 2, 1, f) == 1) pcm.push_back(v);
            fclose(f);
            fprintf(stderr, "[boot] from-file: %zu amostras (%.1fs)\n", pcm.size(),
                    pcm.size() / (double)kSampleRate);
            g_captureStartMs = nowMs();
            emitLine("{\"event\":\"ready\",\"model\":\"" + jsonEscape(modelPath) +
                     "\",\"threads\":" + std::to_string(g_threads) + ",\"vad\":" +
                     (g_vad != nullptr ? "true" : "false") + ",\"source\":\"file\",\"profile\":\"" +
                     std::string(kProfileNames[g_profile]) + "\",\"agcTarget\":" +
                     std::to_string(g_agc.targetDbfs) + ",\"effectiveMaxUtteranceMs\":" + std::to_string(g_fixedWindowMs > 0 ? g_fixedWindowMs : kMaxUtteranceMs) +
                     ",\"processingMode\":\"" + (g_fixedWindowMs > 0 ? "fixed-window" : "vad-natural") + "\",\"language\":\"pt\",\"translate\":false,\"temperature\":0,\"temperatureInc\":0,\"audioCtxPolicy\":\"512<=9s;0>9s\",\"sampleRate\":16000}");
            emitLine("{\"event\":\"status\",\"listening\":true}");
            std::thread transcriber(transcriberLoop);
            std::thread vad(vadLoop);
            for (size_t offset = 0; offset < pcm.size(); offset += kFrame) {
                std::vector<float> frame;
                for (size_t i = offset; i < pcm.size() && i < offset + kFrame; i++) {
                    frame.push_back(pcm[i] / 32768.0f);
                }
                frame.resize(kFrame, 0.0f);
                // Usa o mesmo caminho que o microfone/stream para que a
                // telemetria contabilize exatamente todo o PCM injetado.
                pushSamples(frame.data(), frame.size());
                std::this_thread::sleep_for(std::chrono::milliseconds(32));
            }
            g_flushHandled.store(false);
            g_flushRequested.store(true);
            // Espera que a fila esvazie E que a inferência em curso termine: sem isto,
            // um clipe lento (máquina carregada) perdia o último final e contava 100 % de WER.
            drainPendingWork(flushWaitMs);
            emitBacklogSnapshot();
            g_running.store(false);
            g_jobCv.notify_all();
            transcriber.join();
            vad.join();
            writeContinuousDump();
            if (g_vad != nullptr) whisper_vad_free(g_vad);
            whisper_free(g_ctx);
            emitLine("{\"event\":\"status\",\"listening\":false}");
            emitLine("{\"event\":\"done\"}");
            return 0;
        }

        fprintf(stderr, "[boot] a pedir microfone\n");
        __block BOOL granted = NO;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                 completionHandler:^(BOOL ok) {
                                     granted = ok;
                                     dispatch_semaphore_signal(sem);
                                 }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
        if (!granted) {
            emitError("Microfone bloqueado pelo macOS. Autoriza em Ajustes do Sistema → Privacidade e Segurança → Microfone.");
            return 4;
        }

        fprintf(stderr, "[boot] permissao: %s\n", granted ? "concedida" : "negada");
        AudioCapture *capture = [[AudioCapture alloc] init];
        NSString *problem = nil;
        if (![capture startWithError:&problem]) {
            emitError([problem UTF8String] ?: "Falha ao abrir o microfone.");
            return 5;
        }

        fprintf(stderr, "[boot] captura a arrancar\n");
        g_captureStartMs = nowMs();
        g_capturing.store(true);

        emitLine("{\"event\":\"ready\",\"model\":\"" + jsonEscape(modelPath) +
                 "\",\"threads\":" + std::to_string(g_threads) +
                 ",\"vad\":" + (g_vad != nullptr ? "true" : "false") + ",\"profile\":\"" +
                 std::string(kProfileNames[g_profile]) + "\",\"agcTarget\":" +
                 std::to_string(g_agc.targetDbfs) + ",\"effectiveMaxUtteranceMs\":" + std::to_string(g_fixedWindowMs > 0 ? g_fixedWindowMs : kMaxUtteranceMs) +
                 ",\"processingMode\":\"" + (g_fixedWindowMs > 0 ? "fixed-window" : "vad-natural") + "\",\"language\":\"pt\",\"translate\":false,\"temperature\":0,\"temperatureInc\":0,\"audioCtxPolicy\":\"512<=9s;0>9s\",\"sampleRate\":16000,\"audioDevice\":\"AVAudioEngine.system-default-input\"}");
        emitLine("{\"event\":\"status\",\"listening\":true}");

        std::thread transcriber(transcriberLoop);
        std::thread vad(vadLoop);

        // Fica vivo até o pai fechar o stdin ou mandar SIGTERM.
        char line[256];
        while (fgets(line, sizeof(line), stdin) != nullptr) {
            std::string command(line);
            if (command.find("quit") != std::string::npos) break;
        }

        g_flushHandled.store(false);
        g_flushRequested.store(true);
        // O Turbo pode demorar vários segundos: drena a fila e a inferência
        // em curso antes de parar, em vez de matar o sidecar após 1,5 s.
        drainPendingWork(flushWaitMs);
        g_running.store(false);
        g_jobCv.notify_all();
        [capture stop];
        transcriber.join();
        vad.join();
        writeContinuousDump();

        if (g_vad != nullptr) whisper_vad_free(g_vad);
        if (g_ctx != nullptr) whisper_free(g_ctx);
        emitLine("{\"event\":\"status\",\"listening\":false}");
    }
    return 0;
}
