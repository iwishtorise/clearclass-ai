// Processamento de sinal para a captação de fala — tudo local, tudo determinístico.
//
// Três perfis, aplicados ao MESMO áudio, para poderem ser comparados:
//   0 · original      — passthrough (linha de base; não amplifica nem limpa nada)
//   1 · gain          — AGC com limite de ganho + proteção de pico
//   2 · denoise+gain  — subtração espectral + AGC + proteção de pico
//
// Regras que este ficheiro respeita:
//   * nunca amplifica só ruído: o ganho é limitado e a decisão de denoise usa o
//     perfil de ruído de baixa energia da própria frase;
//   * nunca altera a taxa de amostragem (o Whisper continua a receber 16 kHz);
//   * nunca deixa o sinal passar de `peakLimitDb` (proteção de clipping).

#pragma once

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstddef>
#include <vector>

namespace cc {

constexpr float kPi = 3.14159265358979323846f;

struct SignalMetrics {
    float rmsDbfs = -120.0f;
    float peakDbfs = -120.0f;
    float snrDb = 0.0f;
    int clippedSamples = 0;
    bool empty = true;
};

struct AgcConfig {
    float targetDbfs = -20.0f;    // nível RMS desejado
    float maxGainDb = 24.0f;      // teto do ganho aplicado
    float attackMs = 10.0f;       // sobe depressa
    float releaseMs = 200.0f;     // desce devagar
    float peakLimitDbfs = -1.0f;  // nunca passar daqui
};

inline float toDbfs(float amplitude) {
    if (amplitude <= 1e-7f) return -120.0f;
    return 20.0f * std::log10(amplitude);
}

inline float percentileDbfs(std::vector<float> values, float fraction) {
    if (values.empty()) return -120.0f;
    std::sort(values.begin(), values.end());
    const size_t index = (size_t)std::min(values.size() - 1, (size_t)(fraction * (values.size() - 1)));
    return values[index];
}

/** RMS, pico, amostras em clipping e SNR estimado por percentis de energia. */
inline SignalMetrics measure(const std::vector<float> &samples, int frame = 512) {
    SignalMetrics metrics;
    if (samples.empty()) return metrics;
    metrics.empty = false;

    double sum = 0.0;
    float peak = 0.0f;
    int clipped = 0;
    for (float s : samples) {
        const float a = std::fabs(s);
        sum += (double)s * s;
        if (a > peak) peak = a;
        if (a >= 0.999f) clipped++;
    }

    metrics.rmsDbfs = toDbfs((float)std::sqrt(sum / samples.size()));
    metrics.peakDbfs = toDbfs(peak);
    metrics.clippedSamples = clipped;

    std::vector<float> frameLevels;
    for (size_t offset = 0; offset + frame <= samples.size(); offset += frame) {
        double frameSum = 0.0;
        for (size_t i = 0; i < (size_t)frame; i++) frameSum += (double)samples[offset + i] * samples[offset + i];
        frameLevels.push_back(toDbfs((float)std::sqrt(frameSum / frame)));
    }
    if (frameLevels.size() >= 4) {
        const float noise = percentileDbfs(frameLevels, 0.1f);
        const float speech = percentileDbfs(frameLevels, 0.9f);
        metrics.snrDb = std::max(0.0f, speech - noise);
    }
    return metrics;
}

/** AGC por frames com ataque/rápidos, release/lento e limiter de pico. */
inline float applyAgc(std::vector<float> &samples, const AgcConfig &config, int window = 512) {
    if (samples.empty()) return 0.0f;

    const float target = std::pow(10.0f, config.targetDbfs / 20.0f);
    const float maxGain = std::pow(10.0f, config.maxGainDb / 20.0f);
    const float limit = std::pow(10.0f, config.peakLimitDbfs / 20.0f);

    const float frameMs = 1000.0f * window / 16000.0f;
    const float attack = std::exp(-frameMs / std::max(1.0f, config.attackMs));
    const float release = std::exp(-frameMs / std::max(1.0f, config.releaseMs));

    float smoothed = 1.0f;
    bool first = true;

    for (size_t offset = 0; offset < samples.size(); offset += window) {
        const size_t end = std::min(samples.size(), offset + (size_t)window);
        double sum = 0.0;
        float peak = 0.0f;
        for (size_t i = offset; i < end; i++) {
            sum += (double)samples[i] * samples[i];
            peak = std::max(peak, std::fabs(samples[i]));
        }
        const float rms = (float)std::sqrt(sum / std::max<size_t>(1, end - offset));

        float wanted = 1.0f;
        if (rms > 1e-6f) wanted = std::min(maxGain, std::max(1.0f, target / rms));
        if (!first) {
            const float coefficient = wanted < smoothed ? attack : release;
            smoothed = coefficient * smoothed + (1.0f - coefficient) * wanted;
        } else {
            smoothed = wanted;
            first = false;
        }

        float gain = std::min(smoothed, maxGain);
        if (peak > 1e-6f && peak * gain > limit) gain = limit / peak;

        for (size_t i = offset; i < end; i++) {
            float value = samples[i] * gain;
            if (value > limit) value = limit;
            if (value < -limit) value = -limit;
            samples[i] = value;
        }
    }

    // Ganho efetivo (útil para as métricas): compara o RMS final com o inicial.
    double before = 0.0, after = 0.0;
    for (float s : samples) {
        before += 0.0;  // cálculo feito abaixo com o original guardado pelo chamador
        after += (double)s * s;
    }
    (void)before;
    return 0.0f;
}

// ---------------------------------------------------------------- FFT 512 ---

inline void fft(std::vector<std::complex<float>> &data, bool inverse) {
    const size_t n = data.size();
    for (size_t i = 1, j = 0; i < n; i++) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std::swap(data[i], data[j]);
    }
    for (size_t length = 2; length <= n; length <<= 1) {
        const float angle = 2.0f * kPi / (float)length * (inverse ? 1.0f : -1.0f);
        const std::complex<float> step(std::cos(angle), std::sin(angle));
        for (size_t i = 0; i < n; i += length) {
            std::complex<float> w(1.0f, 0.0f);
            for (size_t k = 0; k < length / 2; k++) {
                const std::complex<float> u = data[i + k];
                const std::complex<float> v = data[i + k + length / 2] * w;
                data[i + k] = u + v;
                data[i + k + length / 2] = u - v;
                w *= step;
            }
        }
    }
    if (inverse) {
        for (auto &value : data) value /= (float)n;
    }
}

/**
 * Subtração espectral suave.
 *
 * O perfil de ruído vem dos frames de menor energia da própria frase (15 % mais
 * baixos), por isso o que se remove é o fundo constante, não a fala. O piso de
 * 5 % evita o "musical noise" típico de subtração agressiva.
 */
inline std::vector<float> denoise(const std::vector<float> &samples) {
    const size_t n = 512;
    const size_t hop = n / 2;
    if (samples.size() < n * 2) return samples;

    std::vector<float> window(n);
    for (size_t i = 0; i < n; i++) window[i] = 0.5f - 0.5f * std::cos(2.0f * kPi * (float)i / (float)(n - 1));

    struct Frame {
        size_t offset;
        std::vector<std::complex<float>> spectrum;
        float energy;
    };
    std::vector<Frame> frames;
    for (size_t offset = 0; offset + n <= samples.size(); offset += hop) {
        Frame frame;
        frame.offset = offset;
        frame.spectrum.resize(n);
        double energy = 0.0;
        for (size_t i = 0; i < n; i++) {
            const float value = samples[offset + i] * window[i];
            frame.spectrum[i] = std::complex<float>(value, 0.0f);
            energy += (double)value * value;
        }
        fft(frame.spectrum, false);
        frame.energy = (float)(energy / n);
        frames.push_back(std::move(frame));
    }
    if (frames.size() < 4) return samples;

    std::vector<float> energies;
    energies.reserve(frames.size());
    for (const auto &frame : frames) energies.push_back(frame.energy);
    std::sort(energies.begin(), energies.end());
    const float noiseThreshold = energies[(size_t)(0.15f * (energies.size() - 1))];

    std::vector<float> noiseMagnitude(n / 2 + 1, 0.0f);
    int noiseFrames = 0;
    for (const auto &frame : frames) {
        if (frame.energy > noiseThreshold) continue;
        noiseFrames++;
        for (size_t k = 0; k <= n / 2; k++) noiseMagnitude[k] += std::abs(frame.spectrum[k]);
    }
    if (noiseFrames == 0) return samples;
    for (float &value : noiseMagnitude) value /= (float)noiseFrames;

    std::vector<float> output(samples.size(), 0.0f);
    std::vector<float> weight(samples.size(), 0.0f);

    for (auto &frame : frames) {
        for (size_t k = 0; k <= n / 2; k++) {
            const float magnitude = std::abs(frame.spectrum[k]);
            const float phase = std::arg(frame.spectrum[k]);
            const float subtracted = std::max(magnitude - 1.5f * noiseMagnitude[k], 0.05f * magnitude);
            frame.spectrum[k] = std::polar(subtracted, phase);
            if (k > 0 && k < n / 2) {
                frame.spectrum[n - k] = std::polar(subtracted, -phase);
            }
        }
        fft(frame.spectrum, true);
        for (size_t i = 0; i < n; i++) {
            output[frame.offset + i] += frame.spectrum[i].real() * window[i];
            weight[frame.offset + i] += window[i] * window[i];
        }
    }
    for (size_t i = 0; i < output.size(); i++) {
        if (weight[i] > 1e-3f) output[i] /= weight[i];
    }
    return output;
}

struct ProfileResult {
    std::vector<float> samples;
    float gainDb = 0.0f;
    bool clipped = false;
};

/** Aplica o perfil pedido sobre uma cópia do áudio. */
inline ProfileResult applyProfile(const std::vector<float> &input, int profile, const AgcConfig &config) {
    ProfileResult result;
    result.samples = input;
    if (profile == 0) return result;  // original: não toca em nada

    if (profile == 2) result.samples = denoise(result.samples);

    const double beforeSum = [&] {
        double sum = 0.0;
        for (float s : result.samples) sum += (double)s * s;
        return sum;
    }();

    applyAgc(result.samples, config);

    double afterSum = 0.0;
    float peak = 0.0f;
    for (float s : result.samples) {
        afterSum += (double)s * s;
        peak = std::max(peak, std::fabs(s));
    }
    if (beforeSum > 1e-9 && afterSum > 1e-9) {
        result.gainDb = (float)(10.0 * std::log10(afterSum / beforeSum));
    }
    result.clipped = peak >= std::pow(10.0f, config.peakLimitDbfs / 20.0f) - 1e-4f;
    return result;
}

}  // namespace cc
