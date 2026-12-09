import AVFoundation
import AudioToolbox
import Combine

/// Motor de ruído mascarador para iOS/macOS.
///
/// Grafo: player (buffer em loop) -> EQ (passa-baixo do perfil ambiente)
///        -> dynamics (limitador) -> mainMixer -> saída.
/// O teto de volume e a profundidade do ducking vêm de `Policy` (gerada a partir
/// de shared/policy.json), nunca de literais na app.
@MainActor
public final class NoiseGenerator: ObservableObject {
    @Published public private(set) var profile: NoiseProfile = .pink
    @Published public private(set) var volumePercent: Double = Policy.defaultVolumePercent
    @Published public private(set) var isRunning = false
    @Published public private(set) var isDucked = false
    @Published public private(set) var duckingEnabled = true

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lowPass = AVAudioUnitEQ(numberOfBands: 1)
    /// Limitador real da Apple (AU 'lmtr'): AVAudioUnitDynamicsProcessor não existe na SDK.
    /// O teto de pico do AU é 0 dBFS e a nossa cadeia nunca passa de 0.4 de ganho.
    private let limiter = AVAudioUnitEffect(
        audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    )
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)
    private var fadeTask: Task<Void, Never>?
    private var haltTask: Task<Void, Never>?

    public init() {
        configureGraph()
    }

    // MARK: - API pública

    public func start() {
        guard !isRunning else { return }
        haltTask?.cancel()
        haltTask = nil
        fadeTask?.cancel()
        do {
            try activateAudioSession()
        } catch {
            return
        }
        guard let buffer = makeBuffer(for: profile) else { return }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            return
        }

        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.volume = 0
        player.play()
        isRunning = true
        rampVolume(to: Float(Policy.linearGain(percent: volumePercent)), overMs: Policy.fadeInMs)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        isDucked = false
        rampVolume(to: 0, overMs: Policy.fadeOutMs)
        haltTask?.cancel()
        haltTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Policy.fadeOutMs + 40) * 1_000_000))
            guard !Task.isCancelled else { return }
            self?.halt()
            self?.haltTask = nil
        }
    }

    /// Silêncio imediato: rampa curta e paragem.
    public func panic() {
        haltTask?.cancel()
        isDucked = false
        isRunning = false
        rampVolume(to: 0, overMs: Policy.silenceRampMs)
        haltTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Policy.silenceRampMs + 20) * 1_000_000))
            guard !Task.isCancelled else { return }
            self?.halt()
            self?.haltTask = nil
        }
    }

    public func setVolume(percent: Double) {
        volumePercent = min(max(percent, 0), Policy.volumeCeilingPercent)
        guard isRunning else { return }
        rampVolume(to: Float(currentTargetGain()), overMs: 120)
    }

    public func setDucked(_ on: Bool) {
        let next = on && duckingEnabled
        isDucked = next
        guard isRunning else { return }
        let ms = next ? Policy.duckAttackMs : Policy.duckReleaseMs
        rampVolume(to: Float(currentTargetGain()), overMs: ms)
    }

    public func setDuckingEnabled(_ enabled: Bool) {
        duckingEnabled = enabled
        if !enabled { setDucked(false) }
    }

    public func setProfile(_ next: NoiseProfile) {
        guard next != profile else { return }
        profile = next
        lowPass.bands[0].frequency = next == .ambient ? 900 : 20_000
        guard isRunning, let buffer = makeBuffer(for: next) else { return }

        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.volume = Float(currentTargetGain())
        player.play()
    }

    // MARK: - Interno

    private func currentTargetGain() -> Double {
        let base = Policy.linearGain(percent: volumePercent)
        return isDucked ? base * (Policy.duckDepthPercent / 100) : base
    }

    private func configureGraph() {
        guard let format else { return }

        engine.attach(player)
        engine.attach(lowPass)
        engine.attach(limiter)

        engine.connect(player, to: lowPass, format: format)
        engine.connect(lowPass, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)

        lowPass.bands[0].filterType = .lowPass
        lowPass.bands[0].frequency = 20_000
        lowPass.bands[0].bandwidth = 2
        lowPass.bands[0].bypass = false
    }

    private func activateAudioSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // Match the ASR full-duplex session before starting the Noise engine.
        // ASR can then activate the microphone without replacing the output
        // session or interrupting this engine.
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)
        #endif
    }

    private func halt() {
        player.stop()
        if engine.isRunning { engine.pause() }
    }

    private func rampVolume(to target: Float, overMs: Double) {
        fadeTask?.cancel()
        let steps = max(1, Int(overMs / 20))
        let start = player.volume
        let delta = (max(0, min(1, target)) - start) / Float(steps)
        fadeTask = Task { @MainActor [weak self] in
            for _ in 0..<steps {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard let self else { return }
                self.player.volume = max(0, min(1, self.player.volume + delta))
            }
        }
    }

    private func makeBuffer(for profile: NoiseProfile) -> AVAudioPCMBuffer? {
        guard let format else { return nil }
        let frames = AVAudioFrameCount(48_000 * 6)
        guard
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
            let channel = buffer.floatChannelData?[0]
        else { return nil }

        buffer.frameLength = frames
        let count = Int(frames)

        switch profile {
        case .white:
            for index in 0..<count {
                channel[index] = Float.random(in: -1...1)
            }
        case .pink:
            var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0
            var b4: Float = 0, b5: Float = 0, b6: Float = 0
            for index in 0..<count {
                let w = Float.random(in: -1...1)
                b0 = 0.99886 * b0 + w * 0.0555179
                b1 = 0.99332 * b1 + w * 0.0750759
                b2 = 0.969 * b2 + w * 0.153852
                b3 = 0.8665 * b3 + w * 0.3104856
                b4 = 0.55 * b4 + w * 0.5329522
                b5 = -0.7616 * b5 - w * 0.016898
                channel[index] = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362) * 0.11
                b6 = w * 0.115926
            }
        case .brown, .ambient:
            var last: Float = 0
            for index in 0..<count {
                let w = Float.random(in: -1...1)
                last = (last + 0.02 * w) / 1.02
                channel[index] = last * 3.5
            }
        }

        crossfadeLoop(channel, frames: count, fade: 2_400)
        return buffer
    }

    private func crossfadeLoop(_ data: UnsafeMutablePointer<Float>, frames: Int, fade: Int) {
        let length = min(fade, frames / 4)
        guard length > 0 else { return }
        for index in 0..<length {
            let t = Float(index) / Float(length)
            data[index] = data[index] * t + data[frames - length + index] * (1 - t)
        }
    }
}
