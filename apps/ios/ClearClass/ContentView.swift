import SwiftUI
import ClearClassCore
import AVFoundation

struct ContentView: View {
    @StateObject private var asr = SpeechRecognitionEngine()
    @StateObject private var speechQueue = SerialSpeechQueue()
    @State private var diagnosticsRecorder = PipelineDiagnosticsRecorder()
    @StateObject private var noise = NoiseGenerator()
    @StateObject private var meter = MicrophoneMeter()
    @StateObject private var phone = PhoneMicLink()
    @StateObject private var lessonStore = LessonSessionStore()
    @State private var pass = RecognitionPassState()
    private var transcript: IncrementalTranscript { pass.cursor }
    @State private var chunker = SpeechChunkAggregator(minimumWords: 3, maximumWords: 7, pauseGrace: 0.25, maxTailAge: 0.35)
    @State private var chunkPolicyTask: Task<Void, Never>?
    @State private var liveFlushTask: Task<Void, Never>?
    @State private var liveText = ""
    @State private var stableText = ""
    @State private var voiceEnabled = true
    @State private var inputRoute = "—"
    @State private var outputRoute = "—"
    @State private var asrUpdateNumber = 0
    @State private var chunkNumber = 0
    @State private var currentASROrigin: PipelineDiagnosticsRecorder.Origin?
    @State private var aggregatorOrigins: [PipelineDiagnosticsRecorder.Origin] = []
    @State private var deliveredFrontier = DeliveredTokenFrontier()
    @State private var utteranceDetector = ASRUtteranceDetector()
    @State private var currentUtteranceID: UUID?
    @State private var liveDeliveryActive = false
    @State private var provisionalTailTask: Task<Void, Never>?
    @State private var lessonClockTask: Task<Void, Never>?
    @State private var activeLesson: LessonSession?
    @State private var activeLessonSegments: [LessonTranscriptSegment] = []
    @State private var sessionPaused = false
    @State private var sessionStartedAt: Date?
    @State private var activeSegmentStartedAt: Date?
    @State private var accumulatedLessonDuration: TimeInterval = 0
    @State private var lessonClockNow = Date()
    @State private var finishingLesson = false

    var body: some View {
        TabView {
            HomeView(asr: asr, speechQueue: speechQueue, noise: noise, liveText: liveText, stableText: stableText, sessionActive: activeLesson != nil, sessionPaused: sessionPaused, elapsed: lessonElapsed, voiceEnabled: $voiceEnabled, onStartLesson: beginLesson, onPause: pauseLesson, onResume: resumeLesson, onEndLesson: endLesson).tabItem { Label("Principal", systemImage: "waveform") }
            LessonsView(store: lessonStore).tabItem { Label("Aulas", systemImage: "book.closed") }
            NoiseView(noise: noise).tabItem { Label("Som", systemImage: "waveform.path.ecg") }
            DevicesView(phone: phone, meter: meter, input: inputRoute, output: outputRoute, refreshRoutes: refreshRoutes).tabItem { Label("Dispositivos", systemImage: "hifispeaker.and.homepod") }
            SettingsView(asr: asr, speechQueue: speechQueue, noise: noise, voiceEnabled: $voiceEnabled).tabItem { Label("Definições", systemImage: "slider.horizontal.3") }
            DiagnosticsView(asr: asr, speechQueue: speechQueue).tabItem { Label("Diagnóstico", systemImage: "stethoscope") }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .bottom)
        .tint(ClearClassTheme.pink)
        .onAppear { asr.benchmarkMode = false; refreshRoutes() }
        .onAppear { speechQueue.diagnosticsRecorder = diagnosticsRecorder; speechQueue.noiseGenerator = noise }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in refreshRoutes() }
        .onReceive(asr.passEvents) { event in
            guard !asr.diagnosticASRMode else { return }
            switch event {
            case .begin(let id):
                provisionalTailTask?.cancel(); provisionalTailTask = nil
                if !diagnosticsRecorder.isRecording { diagnosticsRecorder.begin() }
                utteranceDetector = ASRUtteranceDetector(); currentUtteranceID = nil
                appendStable(pass.begin(id))
                startLiveFlush()
            case .volatile(let id, let text):
                guard !text.isEmpty else { return }
                print("\(Date().timeIntervalSince1970) LATENCY_VOLATILE pass=\(id) text=\(text.debugDescription)")
                liveText = text
                pass.observeVolatile(text, id: id)
                scheduleProvisionalTailRelease(id: id)
                let observedAt = Date()
                let delta = pass.deliverVolatile(text, id: id)
                appendStable(delta, passID: id, incremental: true, firstObservedAt: observedAt)
                scheduleChunkPolicy()
            case .stable(let id, let text):
                guard !text.isEmpty else { return }
                pass.observeStablePrefix(text, id: id)
            case .partial(let id, let text):
            guard !text.isEmpty else { return }; liveText = text
            asrUpdateNumber += 1
            let previous = transcript.latestObservedText
            let transition = utteranceDetector.observe(text)
            if case .new(let utteranceID, let reason) = transition {
                let tail = pass.beginUtterance(id)
                if !tail.isEmpty { appendStable(tail, passID: id) }
                // Close the previous utterance before accepting the first
                // committed words of the new one. The frontier remains
                // global for this pass so an overlap cannot be re-delivered.
                flushChunks(reason: "utterance_boundary")
                currentUtteranceID = utteranceID
                print("\(Date().timeIntervalSince1970) ASR_UTTERANCE_TRANSITION passID=\(id) utteranceID=\(utteranceID) reason=\(reason)")
            }
            let suffix = pass.update(text, id: id)
            let sequence = diagnosticsRecorder.recordASR(passID: id, utteranceID: currentUtteranceID, recognizedText: text, stablePrefix: transcript.lastDiagnostic, committedText: transcript.committedText, uncommittedSuffix: transcript.pendingUnstableText, deliveredFrontier: deliveredFrontier.deliveredTokens(for: id).joined(separator: " "), rejectedText: transcript.rejectedText.isEmpty ? nil : transcript.rejectedText, rejectionReason: transcript.rejectionReason.isEmpty ? nil : transcript.rejectionReason)
            if !transcript.rejectedText.isEmpty { print("\(Date().timeIntervalSince1970) ASR_REVISION_REJECTED text=\(transcript.rejectedText.debugDescription) reason=\(transcript.rejectionReason)") }
            currentASROrigin = PipelineDiagnosticsRecorder.Origin(passID: id, asrSequence: sequence, committedAt: nil, firstRecognitionAt: PipelineDiagnosticsRecorder.now(), tokenRange: nil, text: text)
            print("\(Date().timeIntervalSince1970) ASR_UPDATE #\(String(format: "%03d", asrUpdateNumber)) recognizedText=\(text.debugDescription) previousText=\(previous.debugDescription) stablePrefix=\(transcript.lastDiagnostic) committedText=\(transcript.committedText.debugDescription) uncommittedSuffix=\(transcript.pendingUnstableText.debugDescription) pendingTail=\(transcript.pendingUnstableText.debugDescription) aggregatorBuffer=\(chunker.pendingText.debugDescription) chunksCreated=\(chunkNumber) queueDepth=\(speechQueue.queueDepth) synthesizerSpeaking=\(speechQueue.synthesizerIsSpeaking) synthesizerPaused=\(speechQueue.synthesizerIsPaused)")
            let aggregatorBefore = chunker.pendingText
            appendStable(suffix, passID: id); diagnosticsRecorder.updateASRAggregator(sequence: sequence, committedSuffix: suffix, before: aggregatorBefore, after: chunker.pendingText); traceInvariant(label: "ASR_UPDATE")
            scheduleChunkPolicy()
            case .end(let id, let final):
                provisionalTailTask?.cancel(); provisionalTailTask = nil
                chunkPolicyTask?.cancel()
                chunkPolicyTask = nil
                appendStable(pass.end(id, final: final), passID: id)
                flushChunks(reason: "final")
                traceInvariant(label: "ASR_PASS_END")
                diagnosticsRecorder.end()
                if finishingLesson { finalizeLesson() }
            }
        }
        .onDisappear { liveDeliveryActive = false; lessonClockTask?.cancel(); lessonClockTask = nil; chunkPolicyTask?.cancel(); provisionalTailTask?.cancel(); provisionalTailTask = nil; liveFlushTask?.cancel(); liveFlushTask = nil; speechQueue.cancel(); asr.stop(); noise.stop(); meter.stop(); phone.stop() }
    }

    private var lessonElapsed: TimeInterval {
        guard activeLesson != nil else { return 0 }
        guard !sessionPaused, let activeSegmentStartedAt else { return accumulatedLessonDuration }
        return accumulatedLessonDuration + lessonClockNow.timeIntervalSince(activeSegmentStartedAt)
    }

    private func beginLesson() {
        guard activeLesson == nil else { return }
        let now = Date()
        activeLesson = LessonSession(id: UUID(), title: "Aula sem título", startedAt: now, duration: 0, transcript: "", segments: [], aiAnalysis: nil)
        activeLessonSegments = []
        sessionStartedAt = now
        activeSegmentStartedAt = now
        accumulatedLessonDuration = 0
        sessionPaused = false
        finishingLesson = false
        startASR(resetTranscript: true)
        startLessonClock()
    }

    private func pauseLesson() {
        guard activeLesson != nil, !sessionPaused else { return }
        accumulateLessonTime()
        sessionPaused = true
        stopASR()
    }

    private func resumeLesson() {
        guard activeLesson != nil, sessionPaused else { return }
        sessionPaused = false
        activeSegmentStartedAt = Date()
        startASR(resetTranscript: false)
    }

    private func endLesson() {
        guard activeLesson != nil else { return }
        if asr.status == .listening {
            accumulateLessonTime()
            finishingLesson = true
            stopASR()
        } else {
            finalizeLesson()
        }
    }

    private func startASR(resetTranscript: Bool) {
        guard asr.status == .idle else { return }
        liveDeliveryActive = true
        chunkPolicyTask?.cancel(); provisionalTailTask?.cancel(); provisionalTailTask = nil
        deliveredFrontier.reset(); pass = RecognitionPassState()
        chunker = SpeechChunkAggregator(minimumWords: 3, maximumWords: 7, pauseGrace: 0.25, maxTailAge: 0.35)
        liveText = ""
        if resetTranscript { stableText = ""; activeLessonSegments = [] }
        currentASROrigin = nil; aggregatorOrigins.removeAll()
        asr.benchmarkMode = false
        asr.start()
    }

    private func stopASR() {
        liveDeliveryActive = false
        guard asr.status == .listening else { return }
        provisionalTailTask?.cancel(); provisionalTailTask = nil
        liveFlushTask?.cancel(); liveFlushTask = nil
        chunkPolicyTask?.cancel(); chunkPolicyTask = nil
        // stop emits .end synchronously. That handler settles only the final tail.
        asr.stop()
    }

    private func accumulateLessonTime() {
        guard let activeSegmentStartedAt else { return }
        accumulatedLessonDuration += max(0, Date().timeIntervalSince(activeSegmentStartedAt))
        self.activeSegmentStartedAt = nil
    }

    private func startLessonClock() {
        lessonClockTask?.cancel()
        lessonClockTask = Task { @MainActor in
            while !Task.isCancelled, activeLesson != nil {
                lessonClockNow = Date()
                try? await Task.sleep(for: .seconds(1))
            }
            lessonClockTask = nil
        }
    }

    private func finalizeLesson() {
        guard var lesson = activeLesson else { return }
        if !sessionPaused { accumulateLessonTime() }
        lesson.duration = accumulatedLessonDuration
        lesson.transcript = stableText
        lesson.segments = activeLessonSegments
        lessonStore.save(lesson)
        activeLesson = nil
        sessionPaused = false
        finishingLesson = false
        sessionStartedAt = nil
        activeSegmentStartedAt = nil
        accumulatedLessonDuration = 0
        lessonClockTask?.cancel(); lessonClockTask = nil
    }
    private func appendStable(_ text: String) { appendStable(text, passID: nil) }
    private func appendStable(_ text: String, passID: UUID?, incremental: Bool = false, firstObservedAt: Date? = nil) { guard !text.isEmpty else { return }; let effectivePass = passID ?? currentASROrigin?.passID; let reconciled = incremental ? text : effectivePass.map { deliveredFrontier.reconcile(text, passID: $0) } ?? text; guard !reconciled.isEmpty else { print("\(Date().timeIntervalSince1970) AGGREGATOR_OVERLAP_SUPPRESSED text=\(text.debugDescription)"); return }; stableText += (stableText.isEmpty ? "" : " ") + reconciled; if activeLesson != nil { activeLessonSegments.append(LessonTranscriptSegment(id: UUID(), offset: lessonElapsed, text: reconciled)) }; guard voiceEnabled else { return }; let before = chunker.pendingText; if let origin = currentASROrigin, effectivePass == origin.passID { aggregatorOrigins.append(PipelineDiagnosticsRecorder.Origin(passID: origin.passID, asrSequence: origin.asrSequence, committedAt: PipelineDiagnosticsRecorder.now(), firstRecognitionAt: origin.firstRecognitionAt, tokenRange: nil, text: reconciled)) }; let produced = chunker.append(reconciled, now: firstObservedAt ?? Date()); diagnosticsRecorder.recordAggregator(passID: effectivePass, text: reconciled, before: before, after: chunker.pendingText, origins: aggregatorOrigins, firstPendingAt: chunker.pendingAgeStart.map { UInt64($0.timeIntervalSince1970 * 1000) }, maxTailDeadline: chunker.pendingAgeStart.map { UInt64($0.addingTimeInterval(chunker.maxTailAge).timeIntervalSince1970 * 1000) }); for chunk in produced { enqueueChunk(chunk, passID: effectivePass ?? aggregatorOrigins.first?.passID, origins: aggregatorOrigins); aggregatorOrigins.removeAll() } }
    private func flushChunks(reason: String) { guard voiceEnabled, let chunk = chunker.flush(reason: reason) else { return }; enqueueChunk(chunk, origins: aggregatorOrigins); aggregatorOrigins.removeAll() }
    private func scheduleChunkPolicy() {
        guard chunkPolicyTask == nil else { return }
        guard voiceEnabled, let start = chunker.pendingAgeStart else { return }
        print("\(Date().timeIntervalSince1970) CHUNK_POLICY_STARTED first=\(start.timeIntervalSince1970)")
        chunkPolicyTask = Task { @MainActor in
            while !Task.isCancelled && voiceEnabled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                for chunk in chunker.flushIfDue() { enqueueChunk(chunk, origins: aggregatorOrigins); aggregatorOrigins.removeAll() }
                if chunker.pendingText.isEmpty { chunkPolicyTask = nil; return }
            }
        }
    }
    private func scheduleProvisionalTailRelease(id: UUID) {
        provisionalTailTask?.cancel()
        provisionalTailTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, liveDeliveryActive, pass.generation == id else { return }
            let tail = pass.flushProvisionalTail()
            if !tail.isEmpty {
                appendStable(tail, passID: id, incremental: true)
                scheduleChunkPolicy()
            }
            provisionalTailTask = nil
        }
    }

    private func startLiveFlush() {
        guard liveFlushTask == nil else { return }
        liveFlushTask = Task { @MainActor in
            while !Task.isCancelled && liveDeliveryActive {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                guard let id = pass.generation else { continue }
                let suffix = pass.commitSafeVolatile()
                print("\(Date().timeIntervalSince1970) LATENCY_LIVE_TICK pass=\(id) released=\(suffix.debugDescription) rejected=\(transcript.rejectionReason) queueDepth=\(speechQueue.queueDepth)")
                appendStable(suffix, passID: id)
                scheduleChunkPolicy()
                print("\(Date().timeIntervalSince1970) LATENCY_AGGREGATOR pass=\(id) accepted=\(suffix.debugDescription) pending=\(chunker.pendingText.debugDescription)")
            }
            liveFlushTask = nil
        }
    }
    private func enqueueChunk(_ chunk: SpeechChunk, passID: UUID? = nil, origins: [PipelineDiagnosticsRecorder.Origin] = []) { chunkNumber += 1; let id = UUID(); let effectivePassID = passID ?? origins.first?.passID; diagnosticsRecorder.recordChunk(id, text: chunk.text, reason: chunk.reason, passID: effectivePassID, origins: origins); print("\(Date().timeIntervalSince1970) CHUNK_CREATED #\(String(format: "%03d", chunkNumber)) id=\(id) text=\(chunk.text.debugDescription) words=\(chunk.wordCount) reason=\(chunk.reason) age_ms=\(Int(Date().timeIntervalSince(chunk.createdAt) * 1000))"); print("\(Date().timeIntervalSince1970) CHUNK_ENQUEUED #\(String(format: "%03d", chunkNumber)) id=\(id) queueDepthBefore=\(speechQueue.queueDepth)"); speechQueue.enqueue(chunk.text, id: id, firstVolatileAt: chunk.createdAt); traceInvariant(label: "CHUNK_ENQUEUED") }
    private func traceInvariant(label: String) { print("\(Date().timeIntervalSince1970) PIPELINE_STATE label=\(label) committed=\(transcript.committedText.debugDescription) pendingTail=\(transcript.pendingUnstableText.debugDescription) aggregatorBuffer=\(chunker.pendingText.debugDescription) queuePending=\(speechQueue.pendingItemCount) queueActive=\(speechQueue.activeText.debugDescription) queueDepth=\(speechQueue.queueDepth) speaking=\(speechQueue.synthesizerIsSpeaking) paused=\(speechQueue.synthesizerIsPaused)") }
    private func refreshRoutes() { let session = AVAudioSession.sharedInstance(); inputRoute = session.currentRoute.inputs.map(\.portName).joined(separator: ", "); outputRoute = session.currentRoute.outputs.map(\.portName).joined(separator: ", "); if inputRoute.isEmpty { inputRoute = "Sem entrada ativa" }; if outputRoute.isEmpty { outputRoute = "Sem saída ativa" } }
}
