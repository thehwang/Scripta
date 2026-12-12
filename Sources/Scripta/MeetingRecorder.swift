import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScriptaCore
import ScriptaServices
import Speech

final class MeetingRecorder: NSObject, ObservableObject {
    enum State: String {
        case idle = "Idle"
        case recording = "Recording"
        case transcribing = "Transcribing"
        case finalizing = "Finalizing"
        case completed = "Completed"
        case failed = "Failed"
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var statusMessage: String = "Ready to start meeting capture."
    @Published var entries: [TranscriptEntry] = []
    @Published private(set) var finalScript: String = ""
    @Published private(set) var finalTranscriptText: String = ""
    @Published private(set) var transcriptStatus: SessionTranscriptStatus?
    @Published private(set) var exportedFilePath: String = ""
    @Published private(set) var lastError: String = ""
    @Published var saveAudio: Bool = true
    @Published var micMuted: Bool = true
    @Published var echoCancellationMode: EchoCancellationMode = EchoCancellationMode.stored {
        didSet {
            UserDefaults.standard.set(echoCancellationMode.rawValue, forKey: EchoCancellationMode.defaultsKey)
        }
    }

    var isRecording: Bool { state == .recording }
    var isBusyAfterStop: Bool { state == .transcribing || state == .finalizing }
    var canSummarize: Bool {
        state == .completed
            && transcriptStatus == .final
            && !finalTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var canRetryFinalTranscription: Bool {
        state == .completed && transcriptStatus == .finalFailed && !exportedFilePath.isEmpty
    }

    private(set) var suppressAutoSummary = false
    private(set) var sessionTitle: String?
    private(set) var scheduledRecordingId: UUID?

    private var pendingScheduledContext: (title: String, id: UUID)?
    private var pendingSessionLanguage: String?
    private var sessionRecognitionLanguage: String?
    private var scheduledAutoStartActive = false
    private let sleepAssertion = SleepAssertionService()

    static let preventSleepWhileRecordingKey = "Scripta.preventSleepWhileRecording"

    var preventSleepWhileRecording: Bool {
        UserDefaults.standard.object(forKey: Self.preventSleepWhileRecordingKey) as? Bool ?? true
    }

    func syncSleepAssertionWithPreference() {
        let shouldHold = (state == .recording || state == .transcribing || state == .finalizing)
            && preventSleepWhileRecording
        if shouldHold {
            sleepAssertion.acquire()
        } else {
            sleepAssertion.release()
        }
    }

    private var languageForCapture: String {
        sessionRecognitionLanguage ?? recognitionLanguage
    }

    var liveScript: String {
        entries.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n")
    }

    @Published var recognitionLanguage: String = UserDefaults.standard.string(forKey: "Scripta.recognitionLanguage") ?? "en-US" {
        didSet { UserDefaults.standard.set(recognitionLanguage, forKey: "Scripta.recognitionLanguage") }
    }

    static let supportedRecognitionLanguages: [(code: String, name: String)] = [
        ("en-US", "English (US)"),
        ("en-GB", "English (UK)"),
        ("zh-Hans", "中文 (简体)"),
        ("zh-Hant", "中文 (繁體)"),
        ("ja-JP", "日本語"),
        ("ko-KR", "한국어"),
        ("fr-FR", "Français"),
        ("de-DE", "Deutsch"),
        ("es-ES", "Español"),
        ("pt-BR", "Português"),
        ("it-IT", "Italiano"),
        ("ru-RU", "Русский"),
    ]

    private let audioEngine = AVAudioEngine()
    private var speechRecognizer: SFSpeechRecognizer?
    private let systemAudioCapture = SystemAudioCapture()
    private let systemAppendQueue = DispatchQueue(label: "scripta.system-audio-append")
    private let audioWriteQueue = DispatchQueue(label: "scripta.audio-write")
    private let recognitionFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    let whisperEngine = WhisperEngine()
    private var micToWhisperConverter: AVAudioConverter?

    private var micAudioFile: AVAudioFile?
    private var systemAudioFile: AVAudioFile?
    private var micTempURL: URL?
    private var systemTempURL: URL?
    private var pendingFinalMicURL: URL?
    private var pendingFinalSysURL: URL?
    private var finalizationTask: Task<Void, Never>?
    private var finalizationGeneration = UUID()

    private var systemRequest: SFSpeechAudioBufferRecognitionRequest?
    private var systemTask: SFSpeechRecognitionTask?
    private var systemAudioConverter: AVAudioConverter?

    @Published private(set) var recordingStartedAt: Date?
    private var recordingEndedAt: Date?

    private var committedSystemLen: Int = 0
    private var activeSystemIdx: Int?
    private var activeSystemStart: Date?

    private var systemTaskProducedResult = false
    private var systemRetryCount = 0
    private var micBufferCount = 0
    private var systemBufferCount = 0
    private var systemTaskStartTime: Date?
    private var systemTaskCount = 0
    private var systemRecognitionStarted = false
    private var lastTaskCreationTime: Date?
    private static let maxSystemRetries = 120
    private static let minTaskCreationInterval: TimeInterval = 2.0

    private static let commitTimeSec: TimeInterval = 10
    private static let commitChars = 200
    private static let commitCharsWithPunct = 50

    private var isStarting = false
    private var resolvedMicrophoneCapture = ResolvedMicrophoneCapture.resolve(mode: .auto)

    private let pipelineHealthLock = NSLock()
    private var lastSystemBufferAt: Date?
    private var lastRemoteResultAt: Date?
    private var lastAudibleSystemAudioAt: Date?
    private var hadAudibleSystemAudio = false
    private var pipelineWatchdogTask: Task<Void, Never>?
    private var isRecoveringPipeline = false

    private static let pipelineWatchdogInterval: TimeInterval = 10
    private static let systemBufferStallThreshold: TimeInterval = 10
    private static let remoteResultStallThreshold: TimeInterval = 30
    private static let silentCaptureStallThreshold: TimeInterval = 45
    private static let proactiveSpeechTaskRestartInterval: TimeInterval = 300
    private static let audibleRMSThreshold: Float = 0.0008
    private static let maxPendingRecognitionBuffers = 80

    private var pendingRecognitionBuffers: [AVAudioPCMBuffer] = []

    // MARK: Public API

    func configureForScheduledRecording(_ schedule: ScheduledRecording) {
        pendingScheduledContext = (schedule.title, schedule.id)
        scheduledAutoStartActive = true
        if let code = schedule.languageCode, !code.isEmpty {
            pendingSessionLanguage = code
        }
    }

    func startRecording() async {
        guard state != .recording, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        let scheduledContext = pendingScheduledContext
        clearPreviousResult()
        if let pending = scheduledContext {
            sessionTitle = pending.title
            scheduledRecordingId = pending.id
            suppressAutoSummary = true
        }
        if let pendingLang = pendingSessionLanguage, !pendingLang.isEmpty {
            sessionRecognitionLanguage = pendingLang
            pendingSessionLanguage = nil
        } else {
            sessionRecognitionLanguage = recognitionLanguage
        }
        let locale = Locale(identifier: languageForCapture)
        speechRecognizer = SFSpeechRecognizer(locale: locale)
        mplog("startRecording: language=\(languageForCapture), mic=whisper.cpp, system=SFSpeech")

        if !whisperEngine.isLoaded {
            if !whisperEngine.loadModel() {
                state = .idle
                statusMessage = "Whisper model not found. Run the install script or download ggml-base.bin to ~/Library/Application Support/Scripta/models/"
                lastError = "Whisper model missing"
                mplog("startRecording: whisper model not found")
                return
            }
        }

        whisperEngine.language = MeetingLanguage.whisperCode(from: languageForCapture)
        whisperEngine.onTranscript = { [weak self] text in
            guard let self, self.state == .recording, !self.micMuted else { return }
            self.appendWhisperTranscript(text)
        }

        do {
            mplog("startRecording: requesting permissions...")
            try await ensurePermissions()
            mplog("startRecording: permissions OK")

            recordingStartedAt = Date()
            recordingEndedAt = nil
            state = .recording
            statusMessage = "Live captions — You: whisper.cpp, Remote: SFSpeech…"
            syncSleepAssertionWithPreference()

            try await beginRecordingPipeline()

            startAudioWriters()
            startPipelineWatchdog()
            mplog("startRecording: pipeline started, state = recording")
        } catch let error as SystemAudioCapture.CaptureError where error == .permissionDenied {
            recordingStartedAt = nil
            state = .idle
            sleepAssertion.release()
            sessionRecognitionLanguage = nil
            statusMessage = "Screen Recording permission required. Open System Settings → Privacy & Security → Screen Recording → add Scripta."
            lastError = error.localizedDescription
            mplog("startRecording: screen recording permission denied")
            if !scheduledAutoStartActive,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        } catch {
            mplog("startRecording FAILED: \(error.localizedDescription)")
            recordingStartedAt = nil
            state = .idle
            sleepAssertion.release()
            sessionRecognitionLanguage = nil
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
        }
        scheduledAutoStartActive = false
    }

    func releaseMicrophoneCapture() {
        releaseAudioEngine()
    }

    /// Tears down audio capture and Whisper before app exit.
    func prepareForTermination() async {
        mplog("prepareForTermination: shutting down recording pipeline")
        stopPipelineWatchdog()
        systemRequest?.endAudio()
        systemTask?.cancel()
        systemTask = nil
        systemRequest = nil
        releaseAudioEngine()
        whisperEngine.shutdown()
        await systemAudioCapture.stop()
        mplog("prepareForTermination: complete")
    }

    func stopRecording() {
        guard state == .recording else { return }
        state = .transcribing
        statusMessage = "Finishing live captions…"
        mplog("stopRecording: transitioning to transcribing")
        recordingEndedAt = Date()
        syncSleepAssertionWithPreference()

        stopPipelineWatchdog()
        releaseAudioEngine()
        whisperEngine.flush()
        systemRequest?.endAudio()

        Task { await systemAudioCapture.stop() }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if self.state == .transcribing {
                mplog("stopRecording: timeout — forcing export")
                self.finishAndExport()
            }
        }
    }

    func retryFinalTranscription() {
        guard canRetryFinalTranscription else { return }
        let sessionDir = URL(fileURLWithPath: exportedFilePath)
        let mic = pendingFinalMicURL
            ?? sessionDir.appendingPathComponent("audio-mic.m4a")
        let sys = pendingFinalSysURL
            ?? sessionDir.appendingPathComponent("audio-system.m4a")
        let fm = FileManager.default
        let micURL = fm.fileExists(atPath: mic.path) ? mic : nil
        let sysURL = fm.fileExists(atPath: sys.path) ? sys : nil
        startFinalTranscription(sessionDir: sessionDir, micURL: micURL, systemURL: sysURL)
    }

    // MARK: Setup

    private func clearPreviousResult() {
        state = .idle
        statusMessage = "Ready to start meeting capture."
        entries = []
        finalScript = ""
        exportedFilePath = ""
        lastError = ""
        committedSystemLen = 0
        activeSystemIdx = nil; activeSystemStart = nil
        systemTaskProducedResult = false
        systemRetryCount = 0; micBufferCount = 0; systemBufferCount = 0
        systemTaskStartTime = nil; systemTaskCount = 0
        systemRecognitionStarted = false; lastTaskCreationTime = nil
        systemTask?.cancel(); systemTask = nil; systemRequest = nil
        systemAppendQueue.sync { pendingRecognitionBuffers.removeAll() }
        speechRecognizer = nil
        systemAudioConverter = nil
        micAudioFile = nil; systemAudioFile = nil
        micToWhisperConverter = nil
        micTempURL = nil; systemTempURL = nil
        pendingFinalMicURL = nil
        pendingFinalSysURL = nil
        finalizationTask?.cancel()
        finalizationTask = nil
        finalizationGeneration = UUID()
        finalTranscriptText = ""
        transcriptStatus = nil
        whisperEngine.reset()
        stopPipelineWatchdog()
        sleepAssertion.release()
        suppressAutoSummary = false
        sessionTitle = nil
        scheduledRecordingId = nil
        pendingScheduledContext = nil
        pendingSessionLanguage = nil
        sessionRecognitionLanguage = nil
        scheduledAutoStartActive = false
        Task { await systemAudioCapture.stop() }
    }

    private func ensurePermissions() async throws {
        mplog("ensurePermissions: checking mic...")
        var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        mplog("ensurePermissions: mic status = \(micStatus.rawValue)")

        if micStatus == .notDetermined {
            mplog("ensurePermissions: requesting mic access...")
            let granted = await withTaskTimeout(seconds: 15) {
                await AVCaptureDevice.requestAccess(for: .audio)
            } ?? false
            micStatus = granted ? .authorized : AVCaptureDevice.authorizationStatus(for: .audio)
            mplog("ensurePermissions: mic after request = \(micStatus.rawValue), granted=\(granted)")
        }

        if micStatus == .denied || micStatus == .restricted {
            mplog("ensurePermissions: mic denied, opening Settings...")
            await MainActor.run {
                lastError = "Microphone access denied."
                statusMessage = "Open System Settings → Privacy & Security → Microphone → toggle ON for Scripta"
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                await MainActor.run { NSWorkspace.shared.open(url) }
            }
            throw NSError(domain: "Scripta", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone denied. Open System Settings → Privacy & Security → Microphone and enable Scripta."])
        }

        mplog("ensurePermissions: checking speech...")
        var speechStatus = SFSpeechRecognizer.authorizationStatus()
        mplog("ensurePermissions: speech status = \(speechStatus.rawValue)")

        if speechStatus == .notDetermined {
            mplog("ensurePermissions: requesting speech access...")
            speechStatus = await withTaskTimeout(seconds: 8) {
                await withCheckedContinuation { cont in
                    SFSpeechRecognizer.requestAuthorization { s in cont.resume(returning: s) }
                }
            } ?? .denied
            mplog("ensurePermissions: speech request result = \(speechStatus.rawValue)")
        }

        if speechStatus == .denied || speechStatus == .restricted {
            mplog("ensurePermissions: speech denied, opening System Settings...")
            await MainActor.run {
                lastError = "Speech Recognition access denied."
                statusMessage = "Open System Settings → Privacy & Security → Speech Recognition → toggle ON for Scripta"
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                await MainActor.run { NSWorkspace.shared.open(url) }
            }
            throw NSError(domain: "Scripta", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Speech Recognition not authorized. Open System Settings → Privacy & Security → Speech Recognition, find Scripta, and toggle it ON."])
        }
        mplog("ensurePermissions: all OK (mic=notDetermined will be handled by engine)")
    }

    private func withTaskTimeout<T>(seconds: TimeInterval, operation: @escaping () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
            if let first = await group.next() ?? nil {
                group.cancelAll()
                return first
            }
            group.cancelAll()
            return nil
        }
    }

    // MARK: Recording Pipeline (Whisper mic + SFSpeech system)

    private func beginRecordingPipeline() async throws {
        guard let speechRecognizer else {
            throw NSError(domain: "Scripta", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Speech recognizer could not be created for '\(recognitionLanguage)'."])
        }
        if !speechRecognizer.isAvailable || !speechRecognizer.supportsOnDeviceRecognition {
            let langName = Self.supportedRecognitionLanguages.first { $0.code == recognitionLanguage }?.name ?? recognitionLanguage
            throw NSError(domain: "Scripta", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "\(langName) speech model not downloaded. Go to System Settings → Keyboard → Dictation → Languages to download it."])
        }
        mplog("[system] SFSpeech recognizer ready: available=\(speechRecognizer.isAvailable) onDevice=\(speechRecognizer.supportsOnDeviceRecognition)")

        resolvedMicrophoneCapture = ResolvedMicrophoneCapture.resolve(mode: echoCancellationMode)
        mplog("Mic capture profile: \(resolvedMicrophoneCapture.logMessage)")
        statusMessage = "Recording — \(resolvedMicrophoneCapture.statusDetail)"

        try startAudioEngineForWhisper()
        startSystemRecognitionLazily()

        systemAudioCapture.onAudioSampleBuffer = { [weak self] sampleBuffer in
            self?.handleSystemAudioBuffer(sampleBuffer)
        }
        systemAudioCapture.onError = { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.state == .recording || self.state == .transcribing else { return }
                self.setFailure("System audio capture failed: \(error.localizedDescription)")
            }
        }
        try await systemAudioCapture.start()
        mplog("Recording pipeline started: mic→whisper.cpp, system→SFSpeech")
    }

    private func handleSystemAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }

        noteSystemBufferReceived(rms: Self.audioRMS(pcm))
        systemBufferCount += 1
        if systemBufferCount == 1 || systemBufferCount == 10 || systemBufferCount == 100 {
            mplog("System audio: buffer #\(systemBufferCount) frames=\(pcm.frameLength) rate=\(pcm.format.sampleRate) ch=\(pcm.format.channelCount) fmt=\(pcm.format.commonFormat.rawValue)")
        }

        // Write original quality (48 kHz) to the audio file.
        writeSystemAudio(pcm)

        // Downsample to 16 kHz only for SFSpeech recognition.
        let buffer: AVAudioPCMBuffer
        if pcm.format.sampleRate == recognitionFormat.sampleRate &&
            pcm.format.channelCount == recognitionFormat.channelCount &&
            pcm.format.commonFormat == recognitionFormat.commonFormat {
            buffer = pcm
        } else {
            guard let converted = convertToRecognitionFormat(pcm) else { return }
            buffer = converted
        }

        if !systemRecognitionStarted && state == .recording {
            systemRecognitionStarted = true
            DispatchQueue.main.async { [weak self] in
                self?.startSystemRecognitionLazily()
            }
        }

        appendSystemBufferToRecognition(buffer)
    }

    private func appendSystemBufferToRecognition(_ buffer: AVAudioPCMBuffer) {
        systemAppendQueue.async { [weak self] in
            guard let self else { return }
            if let request = self.systemRequest {
                request.append(buffer)
            } else if self.pendingRecognitionBuffers.count < Self.maxPendingRecognitionBuffers {
                self.pendingRecognitionBuffers.append(buffer)
            } else {
                self.pendingRecognitionBuffers.removeFirst()
                self.pendingRecognitionBuffers.append(buffer)
            }
        }
    }

    private func flushPendingRecognitionBuffers(to request: SFSpeechAudioBufferRecognitionRequest) {
        for buffer in pendingRecognitionBuffers {
            request.append(buffer)
        }
        if !pendingRecognitionBuffers.isEmpty {
            mplog("[Remote] flushed \(pendingRecognitionBuffers.count) pending audio buffers")
            pendingRecognitionBuffers.removeAll()
        }
    }

    private func installSystemRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest) {
        systemAppendQueue.async { [weak self] in
            guard let self else { return }
            self.systemRequest = request
            self.flushPendingRecognitionBuffers(to: request)
        }
    }

    private func startSystemRecognitionLazily() {
        guard let speechRecognizer, speechRecognizer.isAvailable,
              state == .recording, systemTask == nil else { return }

        let sysReq = Self.makeSpeechRequest()
        installSystemRecognitionRequest(sysReq)
        systemTaskCount += 1
        systemTaskStartTime = Date()
        lastTaskCreationTime = Date()
        systemTask = speechRecognizer.recognitionTask(with: sysReq) { [weak self] result, error in
            self?.handleRecognitionResult(result: result, error: error, speaker: "Remote")
        }
        mplog("[Remote] SFSpeech task #\(systemTaskCount) created (single recognizer, no mic conflict)")
    }

    private func startAudioEngineForWhisper() throws {
        audioEngine.stop()
        audioEngine.reset()

        let inputNode = audioEngine.inputNode
        inputNode.removeTap(onBus: 0)

        configureVoiceProcessing(on: inputNode)

        let hwFormat = inputNode.inputFormat(forBus: 0)
        mplog("Mic hardware format: rate=\(hwFormat.sampleRate) ch=\(hwFormat.channelCount) bits=\(hwFormat.streamDescription.pointee.mBitsPerChannel)")

        let hwValid = hwFormat.sampleRate > 0 && hwFormat.channelCount > 0
        guard hwValid else {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            }
            throw NSError(
                domain: "Scripta", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Microphone not accessible. Go to System Settings → Privacy & Security → Microphone to check."]
            )
        }

        let whisperFormat = recognitionFormat

        let tapBlock: (AVAudioPCMBuffer, AVAudioTime) -> Void = { [weak self] buffer, _ in
            guard let self else { return }
            self.micBufferCount += 1
            if self.micBufferCount == 1 || self.micBufferCount == 10 || self.micBufferCount == 50 {
                mplog("Mic tap: buffer #\(self.micBufferCount) frames=\(buffer.frameLength) rate=\(buffer.format.sampleRate) ch=\(buffer.format.channelCount)")
            }

            if !self.micMuted {
                self.writeMicAudio(buffer)
            }

            guard !self.micMuted, let ch0 = buffer.floatChannelData?[0] else { return }
            let frameCount = Int(buffer.frameLength)

            if buffer.format.sampleRate == whisperFormat.sampleRate {
                self.whisperEngine.appendSamples(ch0, count: frameCount)
            } else {
                let ratio = whisperFormat.sampleRate / buffer.format.sampleRate
                let outCount = Int(Double(frameCount) * ratio)
                guard outCount > 0 else { return }
                var resampled = [Float](repeating: 0, count: outCount)
                for i in 0..<outCount {
                    let srcIdx = Double(i) / ratio
                    let idx0 = Int(srcIdx)
                    let frac = Float(srcIdx - Double(idx0))
                    let s0 = ch0[min(idx0, frameCount - 1)]
                    let s1 = ch0[min(idx0 + 1, frameCount - 1)]
                    resampled[i] = s0 + frac * (s1 - s0)
                }
                resampled.withUnsafeBufferPointer { ptr in
                    self.whisperEngine.appendSamples(ptr.baseAddress!, count: outCount)
                }
            }
        }

        var strategies: [(String, AVAudioFormat?)] = [("hardware-native", hwFormat)]
        if hwFormat.channelCount > 1 || hwFormat.commonFormat != .pcmFormatFloat32 {
            if let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwFormat.sampleRate, channels: 1, interleaved: false) {
                strategies.append(("mono-float32-hwrate", mono))
            }
        }
        strategies.append(("nil-default", nil))

        var lastError: Error?
        for (label, tapFormat) in strategies {
            inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            audioEngine.reset()

            mplog("Trying tap strategy: \(label) → format=\(tapFormat?.description ?? "nil")")
            do {
                inputNode.installTap(onBus: 0, bufferSize: 4096, format: tapFormat, block: tapBlock)
                audioEngine.prepare()
                try audioEngine.start()
                mplog("Audio engine started with strategy: \(label) → whisper.cpp (ch0 → 16kHz mono)")
                return
            } catch {
                mplog("Strategy '\(label)' failed: \(error.localizedDescription)")
                lastError = error
                inputNode.removeTap(onBus: 0)
            }
        }

        throw lastError ?? NSError(
            domain: "Scripta", code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Could not start audio engine. Make sure no other app is using the microphone."]
        )
    }

    // MARK: Whisper transcript handler (mic / "You")

    private func appendWhisperTranscript(_ text: String) {
        mplog("[You/Whisper] \(String(text.prefix(120)))")
        entries = entries + [TranscriptEntry(speaker: "You", text: text, isCommitted: true)]
    }

    private func updateEntry(at index: Int, _ mutate: (inout TranscriptEntry) -> Void) {
        guard entries.indices.contains(index) else { return }
        var copy = entries
        mutate(&copy[index])
        entries = copy
    }

    // MARK: SFSpeech recognition result handling (system audio / "Remote" only)

    private func handleRecognitionResult(result: SFSpeechRecognitionResult?, error: Error?, speaker: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            if let result {
                self.noteRemoteResultReceived()
                self.systemTaskProducedResult = true
                self.systemRetryCount = 0

                let text = result.bestTranscription.formattedString
                let taskAge = self.systemTaskStartTime.map { -$0.timeIntervalSinceNow } ?? 0
                mplog("[Remote] result (isFinal=\(result.isFinal), taskAge=\(String(format: "%.1f", taskAge))s) len=\(text.count): \(String(text.prefix(120)))")
                self.processPartialResult(result, speaker: speaker)

                if result.isFinal {
                    mplog("[Remote] task #\(self.systemTaskCount) finalized after \(String(format: "%.1f", taskAge))s → restarting")
                    self.handleTaskFinished(willRestart: true)
                }
            }

            if let error {
                let nsError = error as NSError
                let desc = error.localizedDescription
                let taskAge = self.systemTaskStartTime.map { -$0.timeIntervalSinceNow } ?? 0
                let isServiceError = nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1101
                mplog("[Remote] error after \(String(format: "%.1f", taskAge))s: code=\(nsError.code) domain=\(nsError.domain) (state=\(self.state.rawValue), bufs=\(self.systemBufferCount))")

                if desc.contains("access assets") || desc.contains("not available") {
                    let langName = Self.supportedRecognitionLanguages.first { $0.code == self.recognitionLanguage }?.name ?? self.recognitionLanguage
                    self.statusMessage = "\(langName) model downloading or unavailable. Go to Settings → Keyboard → Dictation to download."
                }

                if self.state == .recording && self.systemTaskProducedResult {
                    mplog("[Remote] task had results → restart")
                    self.handleTaskFinished(willRestart: true)
                } else if self.state == .recording {
                    if isServiceError {
                        let delay = min(Double(self.systemRetryCount + 1) * 2.0, 15.0)
                        self.systemRetryCount += 1
                        mplog("[Remote] XPC error 1101 → retry #\(self.systemRetryCount) in \(delay)s")
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.state == .recording else { return }
                            self.restartSystemRecognitionTask()
                        }
                    } else if self.systemRetryCount < Self.maxSystemRetries {
                        self.systemRetryCount += 1
                        let delay = min(Double(self.systemRetryCount) * 0.3, 2.0)
                        mplog("[Remote] retry #\(self.systemRetryCount) in \(delay)s")
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.state == .recording else { return }
                            self.restartSystemRecognitionTask()
                        }
                    } else {
                        mplog("[Remote] max retries reached")
                        self.statusMessage = "Remote channel: speech recognition not responding."
                    }
                } else if self.state == .transcribing {
                    self.handleTaskFinished(willRestart: false)
                }
            }
        }
    }

    private func handleTaskFinished(willRestart: Bool) {
        freezeActiveEntry(speaker: "Remote")

        if willRestart && state == .recording {
            restartSystemRecognitionTask()
        } else {
            systemTask = nil
            if state == .transcribing {
                finishAndExport()
            }
        }
    }

    private func processPartialResult(_ result: SFSpeechRecognitionResult, speaker: String) {
        let fullText = result.bestTranscription.formattedString

        if fullText.count < committedSystemLen {
            committedSystemLen = 0
        }

        guard committedSystemLen < fullText.count else { return }

        let start = fullText.index(fullText.startIndex, offsetBy: committedSystemLen)
        let uncommitted = String(fullText[start...]).trimmingCharacters(in: .whitespaces)
        guard !uncommitted.isEmpty else { return }

        let now = Date()

        var shouldCommit = false
        if let t0 = activeSystemStart {
            let elapsed = now.timeIntervalSince(t0)
            let hasPunct = uncommitted.unicodeScalars.contains { c in
                c == "." || c == "!" || c == "?" ||
                c == "\u{3002}" || c == "\u{FF01}" || c == "\u{FF1F}" ||
                c == "\u{FF0C}" || c == "\u{3001}"
            }
            let isCJK = uncommitted.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
            let punctThreshold = isCJK ? 15 : Self.commitCharsWithPunct
            let lengthThreshold = isCJK ? 60 : Self.commitChars
            let timeThreshold = isCJK ? 12 : Int(Self.commitTimeSec)

            if elapsed > TimeInterval(timeThreshold) && uncommitted.count > (isCJK ? 8 : 30) {
                shouldCommit = true
            } else if hasPunct && uncommitted.count > punctThreshold {
                shouldCommit = true
            } else if uncommitted.count > lengthThreshold {
                shouldCommit = true
            }
        }

        if shouldCommit {
            if let idx = activeSystemIdx, idx < entries.count {
                updateEntry(at: idx) { entry in
                    entry.text = uncommitted
                    entry.isCommitted = true
                }
            } else {
                entries = entries + [TranscriptEntry(speaker: speaker, text: uncommitted, isCommitted: true)]
            }
            committedSystemLen = fullText.count
            activeSystemIdx = nil; activeSystemStart = nil
        } else {
            if let idx = activeSystemIdx, idx < entries.count {
                updateEntry(at: idx) { $0.text = uncommitted }
            } else {
                let newIdx = entries.count
                entries = entries + [TranscriptEntry(speaker: speaker, text: uncommitted)]
                activeSystemIdx = newIdx; activeSystemStart = now
            }
        }
    }

    private func freezeActiveEntry(speaker: String) {
        if let idx = activeSystemIdx, idx < entries.count {
            updateEntry(at: idx) { $0.isCommitted = true }
        }
        activeSystemIdx = nil; activeSystemStart = nil
        committedSystemLen = 0
    }

    private static func makeSpeechRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        return req
    }

    private func restartSystemRecognitionTask() {
        guard let speechRecognizer, speechRecognizer.isAvailable,
              state == .recording else {
            mplog("restartTask [Remote] skipped")
            return
        }

        let sinceLastTask = lastTaskCreationTime.map { -$0.timeIntervalSinceNow } ?? 999
        if sinceLastTask < Self.minTaskCreationInterval {
            let wait = Self.minTaskCreationInterval - sinceLastTask
            mplog("restartTask [Remote] rate-limited, deferring \(String(format: "%.1f", wait))s")
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, self.state == .recording else { return }
                self.restartSystemRecognitionTask()
            }
            return
        }

        systemTask?.cancel()
        systemTask = nil
        systemAppendQueue.sync {
            systemRequest?.endAudio()
            systemRequest = nil
        }

        let newReq = Self.makeSpeechRequest()
        committedSystemLen = 0
        lastTaskCreationTime = Date()
        systemTaskProducedResult = false
        installSystemRecognitionRequest(newReq)
        systemTaskCount += 1
        systemTaskStartTime = Date()
        systemTask = speechRecognizer.recognitionTask(with: newReq) { [weak self] result, error in
            self?.handleRecognitionResult(result: result, error: error, speaker: "Remote")
        }
        mplog("[Remote] SFSpeech task #\(systemTaskCount) restarted")
    }

    // MARK: Pipeline health watchdog

    private func startPipelineWatchdog() {
        stopPipelineWatchdog()
        let now = Date()
        pipelineHealthLock.lock()
        lastSystemBufferAt = now
        lastRemoteResultAt = now
        lastAudibleSystemAudioAt = nil
        hadAudibleSystemAudio = false
        pipelineHealthLock.unlock()

        pipelineWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.pipelineWatchdogInterval * 1_000_000_000))
                guard let self, self.state == .recording else { break }
                await self.evaluatePipelineHealth()
            }
        }
    }

    private func stopPipelineWatchdog() {
        pipelineWatchdogTask?.cancel()
        pipelineWatchdogTask = nil
    }

    private func noteSystemBufferReceived(rms: Float) {
        pipelineHealthLock.lock()
        let now = Date()
        lastSystemBufferAt = now
        if rms >= Self.audibleRMSThreshold {
            lastAudibleSystemAudioAt = now
            hadAudibleSystemAudio = true
        }
        pipelineHealthLock.unlock()
    }

    private func noteRemoteResultReceived() {
        pipelineHealthLock.lock()
        lastRemoteResultAt = Date()
        pipelineHealthLock.unlock()
    }

    @MainActor
    private func evaluatePipelineHealth() async {
        guard state == .recording, !isRecoveringPipeline else { return }

        let now = Date()
        pipelineHealthLock.lock()
        let lastBuffer = lastSystemBufferAt
        let lastRemote = lastRemoteResultAt
        let lastAudible = lastAudibleSystemAudioAt
        let audibleBefore = hadAudibleSystemAudio
        pipelineHealthLock.unlock()

        guard let lastBuffer else { return }

        let bufferStall = now.timeIntervalSince(lastBuffer)
        let remoteStall = lastRemote.map { now.timeIntervalSince($0) } ?? Self.remoteResultStallThreshold + 1
        let audibleStall = lastAudible.map { now.timeIntervalSince($0) }
        let taskAge = systemTaskStartTime.map { now.timeIntervalSince($0) } ?? 0

        if bufferStall >= Self.systemBufferStallThreshold {
            mplog("Watchdog: no system audio buffers for \(String(format: "%.1f", bufferStall))s → restarting capture")
            await recoverSystemAudioCapture(reason: "buffer stall")
            return
        }

        if let audibleStall,
           audibleBefore,
           audibleStall >= Self.silentCaptureStallThreshold,
           remoteStall >= Self.remoteResultStallThreshold {
            mplog(
                "Watchdog: silent system audio for \(String(format: "%.1f", audibleStall))s " +
                "with no remote results → restarting capture"
            )
            await recoverSystemAudioCapture(reason: "silent capture")
            return
        }

        if remoteStall >= Self.remoteResultStallThreshold {
            mplog("Watchdog: no remote results for \(String(format: "%.1f", remoteStall))s → restarting speech task")
            await recoverRemoteRecognition(reason: "result stall")
            return
        }

        if taskAge >= Self.proactiveSpeechTaskRestartInterval {
            mplog("Watchdog: SFSpeech task age \(String(format: "%.0f", taskAge))s → proactive restart")
            await recoverRemoteRecognition(reason: "task age")
        }
    }

    private func recoverSystemAudioCapture(reason: String) async {
        guard state == .recording else { return }
        guard !isRecoveringPipeline else { return }
        isRecoveringPipeline = true
        defer { isRecoveringPipeline = false }

        systemTask?.cancel()
        systemTask = nil
        systemAppendQueue.sync {
            systemRequest?.endAudio()
            systemRequest = nil
            pendingRecognitionBuffers.removeAll()
        }
        systemAudioConverter = nil

        await systemAudioCapture.stop()
        do {
            try await systemAudioCapture.restart()
            let now = Date()
            pipelineHealthLock.lock()
            lastSystemBufferAt = now
            lastRemoteResultAt = now
            pipelineHealthLock.unlock()
            systemRecognitionStarted = true
            await MainActor.run {
                self.restartSystemRecognitionTask()
                self.statusMessage = "Recording — recovered system audio (\(reason))"
            }
            mplog("Watchdog: system audio capture recovered (\(reason))")
        } catch {
            mplog("Watchdog: system audio restart failed: \(error.localizedDescription)")
            await MainActor.run {
                self.statusMessage = "Remote audio capture stalled — recovery failed."
            }
        }
    }

    @MainActor
    private func recoverRemoteRecognition(reason: String) async {
        guard state == .recording, !isRecoveringPipeline else { return }
        isRecoveringPipeline = true
        defer { isRecoveringPipeline = false }

        freezeActiveEntry(speaker: "Remote")
        systemTask?.cancel()
        systemTask = nil
        systemRequest?.endAudio()
        systemRequest = nil
        systemAppendQueue.sync { pendingRecognitionBuffers.removeAll() }
        committedSystemLen = 0
        activeSystemIdx = nil
        activeSystemStart = nil
        restartSystemRecognitionTask()
        statusMessage = "Recording — recovered remote transcription (\(reason))"
        mplog("Watchdog: remote recognition recovered (\(reason))")
    }

    private static func audioRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }

        if let channel = buffer.floatChannelData?[0] {
            var sum: Float = 0
            for index in 0..<frames {
                let sample = channel[index]
                sum += sample * sample
            }
            return sqrt(sum / Float(frames))
        }

        if let channel = buffer.int16ChannelData?[0] {
            var sum: Float = 0
            for index in 0..<frames {
                let sample = Float(channel[index]) / 32_768.0
                sum += sample * sample
            }
            return sqrt(sum / Float(frames))
        }

        return 0
    }

    // MARK: System audio -> Apple Speech recognition request

    private func convertToRecognitionFormat(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if systemAudioConverter == nil {
            systemAudioConverter = AVAudioConverter(from: input.format, to: recognitionFormat)
        }
        guard let converter = systemAudioConverter else { return nil }

        let frameCount = AVAudioFrameCount(
            Double(input.frameLength) * recognitionFormat.sampleRate / input.format.sampleRate + 32
        )
        guard let output = AVAudioPCMBuffer(pcmFormat: recognitionFormat, frameCapacity: max(frameCount, 32)) else {
            return nil
        }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error else { return nil }
        return output
    }

    // MARK: Audio File Writers

    private static let audioFileSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 128_000,
    ]

    private func startAudioWriters() {
        // Always capture temp audio for Final Whisper; `saveAudio` only controls persistence.
        let tmp = FileManager.default.temporaryDirectory

        micTempURL = tmp.appendingPathComponent("mp_mic_\(UUID().uuidString).m4a")
        systemTempURL = tmp.appendingPathComponent("mp_sys_\(UUID().uuidString).m4a")

        do {
            let file = try AVAudioFile(
                forWriting: micTempURL!,
                settings: Self.audioFileSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            micAudioFile = file
            mplog("Audio writer: mic → \(micTempURL!.lastPathComponent)")
        } catch {
            mplog("Failed to create mic audio file: \(error)")
        }

        do {
            let file = try AVAudioFile(
                forWriting: systemTempURL!,
                settings: Self.audioFileSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            systemAudioFile = file
            mplog("Audio writer: system → \(systemTempURL!.lastPathComponent)")
        } catch {
            mplog("Failed to create system audio file: \(error)")
        }
    }

    private func writeMicAudio(_ buffer: AVAudioPCMBuffer) {
        guard let file = micAudioFile else { return }

        guard let ch0 = buffer.floatChannelData?[0] else { return }
        let frames = buffer.frameLength

        let outFormat = file.processingFormat
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(Double(frames) * ratio)
        guard outFrames > 0, let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outFrames) else { return }
        output.frameLength = outFrames

        guard let outPtr = output.floatChannelData?[0] else { return }
        if abs(ratio - 1.0) < 0.001 {
            memcpy(outPtr, ch0, Int(frames) * MemoryLayout<Float>.size)
        } else {
            let srcCount = Int(frames)
            let dstCount = Int(outFrames)
            for i in 0..<dstCount {
                let srcIdx = Double(i) / ratio
                let idx0 = Int(srcIdx)
                let frac = Float(srcIdx - Double(idx0))
                let s0 = ch0[min(idx0, srcCount - 1)]
                let s1 = ch0[min(idx0 + 1, srcCount - 1)]
                outPtr[i] = s0 + frac * (s1 - s0)
            }
        }

        audioWriteQueue.async {
            do { try file.write(from: output) }
            catch { mplog("Mic write error: \(error)") }
        }
    }

    private func writeSystemAudio(_ buffer: AVAudioPCMBuffer) {
        guard let file = systemAudioFile else { return }

        let outFormat = file.processingFormat
        let outBuf: AVAudioPCMBuffer

        if buffer.format == outFormat {
            outBuf = buffer
        } else {
            let frameCount = AVAudioFrameCount(
                Double(buffer.frameLength) * outFormat.sampleRate / buffer.format.sampleRate + 32
            )
            guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: max(frameCount, 32)) else { return }

            let converter = AVAudioConverter(from: buffer.format, to: outFormat)!
            var provided = false
            var err: NSError?
            let status = converter.convert(to: output, error: &err) { _, outStatus in
                if provided { outStatus.pointee = .noDataNow; return nil }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, output.frameLength > 0 else { return }
            outBuf = output
        }

        audioWriteQueue.async {
            do { try file.write(from: outBuf) }
            catch { mplog("System write error: \(error)") }
        }
    }

    private func stopAudioWriters(completion: @escaping (URL?, URL?) -> Void) {
        let micURL = micTempURL
        let sysURL = systemTempURL

        audioWriteQueue.async { [weak self] in
            self?.micAudioFile = nil
            self?.systemAudioFile = nil

            let fm = FileManager.default
            let validMic: URL? = micURL.flatMap { url in
                guard let sz = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int, sz > 1024 else { return nil }
                return url
            }
            let validSys: URL? = sysURL.flatMap { url in
                guard let sz = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int, sz > 1024 else { return nil }
                return url
            }

            DispatchQueue.main.async {
                mplog("Audio writers stopped: mic=\(validMic?.lastPathComponent ?? "nil") sys=\(validSys?.lastPathComponent ?? "nil")")
                completion(validMic, validSys)
            }
        }
    }

    // MARK: Finish & export

    private func finishAndExport() {
        guard state == .transcribing else { return }
        mplog("finishAndExport: live entries=\(entries.count) (not written to disk)")

        stopAudioWriters { [weak self] micURL, sysURL in
            self?.doExport(micAudioURL: micURL, systemAudioURL: sysURL)
        }
    }

    private func doExport(micAudioURL: URL?, systemAudioURL: URL?) {
        do {
            let sessionDir = try ScriptExporter.exportSessionShell(
                micAudioURL: micAudioURL,
                systemAudioURL: systemAudioURL,
                persistAudio: saveAudio,
                startedAt: recordingStartedAt,
                endedAt: recordingEndedAt ?? Date(),
                language: languageForCapture,
                title: sessionTitle,
                scheduledRecordingId: scheduledRecordingId,
                transcriptStatus: SessionTranscriptStatus.finalizing.rawValue
            )
            exportedFilePath = sessionDir.path

            let fm = FileManager.default
            let persistedMic = sessionDir.appendingPathComponent("audio-mic.m4a")
            let persistedSys = sessionDir.appendingPathComponent("audio-system.m4a")
            let micForFinal = fm.fileExists(atPath: persistedMic.path) ? persistedMic : micAudioURL
            let sysForFinal = fm.fileExists(atPath: persistedSys.path) ? persistedSys : systemAudioURL
            pendingFinalMicURL = micForFinal
            pendingFinalSysURL = sysForFinal

            // Drop temp copies that were persisted into the session folder.
            if saveAudio {
                if let micAudioURL, micForFinal != micAudioURL {
                    try? fm.removeItem(at: micAudioURL)
                }
                if let systemAudioURL, sysForFinal != systemAudioURL {
                    try? fm.removeItem(at: systemAudioURL)
                }
            }

            startFinalTranscription(sessionDir: sessionDir, micURL: micForFinal, systemURL: sysForFinal)
            mplog("doExport: session shell at \(sessionDir.path); starting Final Whisper")
        } catch {
            setFailure("Failed to export: \(error.localizedDescription)")
        }
    }

    private func startFinalTranscription(sessionDir: URL, micURL: URL?, systemURL: URL?) {
        finalizationTask?.cancel()
        let generation = UUID()
        finalizationGeneration = generation

        state = .finalizing
        transcriptStatus = .finalizing
        finalTranscriptText = ""
        finalScript = ""
        lastError = ""
        statusMessage = "Generating final transcript…"
        syncSleepAssertionWithPreference()
        ScriptExporter.updateTranscriptStatus(
            in: sessionDir,
            status: .finalizing,
            entryCount: 0,
            engine: nil
        )

        // Free realtime whisper Metal context before file ASR (reloadable next session).
        whisperEngine.unloadModel()

        let language = languageForCapture
        finalizationTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<TranscriptionResult, Error>
            do {
                let transcription = try SessionFinalTranscription.transcribeMixed(
                    micURL: micURL,
                    systemURL: systemURL,
                    recognitionLanguage: language
                )
                try SessionFinalTranscription.writeFinalArtifacts(result: transcription, to: sessionDir)
                result = .success(transcription)
            } catch {
                result = .failure(error)
            }

            await MainActor.run { [weak self] in
                guard let recorder = self else { return }
                guard recorder.finalizationGeneration == generation else { return }
                switch result {
                case .success(let transcription):
                    recorder.applyFinalSuccess(
                        transcription,
                        sessionDir: sessionDir,
                        micURL: micURL,
                        systemURL: systemURL
                    )
                case .failure(let error):
                    recorder.applyFinalFailure(
                        error,
                        sessionDir: sessionDir,
                        micURL: micURL,
                        systemURL: systemURL
                    )
                }
            }
        }
    }

    private func applyFinalSuccess(
        _ transcription: TranscriptionResult,
        sessionDir: URL,
        micURL: URL?,
        systemURL: URL?
    ) {
        let plain = transcription.text
        finalTranscriptText = plain
        finalScript = plain
        transcriptStatus = .final
        ScriptExporter.updateTranscriptStatus(
            in: sessionDir,
            status: .final,
            entryCount: transcription.segments.count,
            engine: transcription.engine
        )

        if !saveAudio {
            cleanupTempAudio(micURL: micURL, systemURL: systemURL)
        }

        state = .completed
        syncSleepAssertionWithPreference()
        let folderName = sessionDir.lastPathComponent
        if scheduledRecordingId != nil {
            let name = sessionTitle ?? "Meeting"
            statusMessage = "Scheduled \"\(name)\" final transcript ready — \(folderName)."
        } else {
            statusMessage = "Final transcript ready (\(transcription.segments.count) segments)."
        }
        mplog("Final transcript OK: segments=\(transcription.segments.count) path=\(sessionDir.path)")
    }

    private func applyFinalFailure(
        _ error: Error,
        sessionDir: URL,
        micURL: URL?,
        systemURL: URL?
    ) {
        transcriptStatus = .finalFailed
        finalTranscriptText = ""
        finalScript = ""
        lastError = error.localizedDescription
        ScriptExporter.updateTranscriptStatus(
            in: sessionDir,
            status: .finalFailed,
            entryCount: 0,
            engine: nil
        )
        state = .completed
        syncSleepAssertionWithPreference()
        statusMessage = "Final transcript failed — live captions were not saved. Retry when ready."
        mplog("Final transcript FAILED: \(error.localizedDescription)")

        // Keep audio around for retry when possible.
        if !saveAudio {
            pendingFinalMicURL = micURL
            pendingFinalSysURL = systemURL
        }
    }

    private func cleanupTempAudio(micURL: URL?, systemURL: URL?) {
        let fm = FileManager.default
        if let micURL, micURL.lastPathComponent.hasPrefix("mp_mic_") {
            try? fm.removeItem(at: micURL)
        }
        if let systemURL, systemURL.lastPathComponent.hasPrefix("mp_sys_") {
            try? fm.removeItem(at: systemURL)
        }
    }

    private func releaseAudioEngine() {
        let inputNode = audioEngine.inputNode
        inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        disableVoiceProcessing(on: inputNode)
        audioEngine.reset()
        mplog("Audio engine released")
    }

    private func configureVoiceProcessing(on inputNode: AVAudioInputNode) {
        if !resolvedMicrophoneCapture.usesVoiceProcessing {
            disableVoiceProcessing(on: inputNode)
            mplog("Voice Processing IO skipped — \(resolvedMicrophoneCapture.logMessage)")
            return
        }

        do {
            try inputNode.setVoiceProcessingEnabled(true)
            if #available(macOS 14.0, *) {
                inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
                mplog("Voice Processing IO enabled (AEC + noise suppression, ducking disabled)")
            } else {
                mplog("Voice Processing IO enabled (AEC + noise suppression)")
            }
        } catch {
            mplog("Voice Processing IO failed: \(error.localizedDescription) — continuing without AEC")
        }
    }

    private func disableVoiceProcessing(on inputNode: AVAudioInputNode) {
        do {
            try inputNode.setVoiceProcessingEnabled(false)
        } catch {
            mplog("disableVoiceProcessing failed: \(error.localizedDescription)")
        }
    }

    private func setFailure(_ message: String) {
        state = .failed
        lastError = message
        statusMessage = "Failed: \(message)"
        mplog("FAILURE: \(message)")
        sleepAssertion.release()
        stopPipelineWatchdog()
        releaseAudioEngine()
        whisperEngine.reset()
        Task { await systemAudioCapture.stop() }
        systemRequest?.endAudio()
        systemTask?.cancel()
        systemTask = nil; systemRequest = nil
    }

    // MARK: CMSampleBuffer -> AVAudioPCMBuffer

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return nil
        }
        var asbd = asbdPointer.pointee
        guard let inputFormat = AVAudioFormat(streamDescription: &asbd) else {
            return nil
        }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return nil
        }
        pcmBuffer.frameLength = pcmBuffer.frameCapacity

        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil)
        )

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let sourceBuffers = UnsafeMutableAudioBufferListPointer(&audioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
        let count = min(sourceBuffers.count, destinationBuffers.count)

        for idx in 0..<count {
            guard let sourceData = sourceBuffers[idx].mData,
                  let destinationData = destinationBuffers[idx].mData else {
                continue
            }
            let bytesToCopy = min(
                Int(sourceBuffers[idx].mDataByteSize),
                Int(destinationBuffers[idx].mDataByteSize)
            )
            memcpy(destinationData, sourceData, bytesToCopy)
            destinationBuffers[idx].mDataByteSize = UInt32(bytesToCopy)
        }

        return pcmBuffer
    }
}
