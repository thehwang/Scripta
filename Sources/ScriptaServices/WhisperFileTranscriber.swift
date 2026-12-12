import CWhisper
import Foundation
import ScriptaCore

public enum WhisperFileTranscriberError: Error, LocalizedError, Equatable {
    case modelNotFound(String)
    case modelLoadFailed(String)
    case inferenceFailed(Int32)
    case shuttingDown

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let path):
            return "Whisper model not found at \(path)"
        case .modelLoadFailed(let path):
            return "Failed to load Whisper model at \(path)"
        case .inferenceFailed(let code):
            return "whisper_full failed with code \(code)"
        case .shuttingDown:
            return "Transcriber is shut down"
        }
    }
}

/// Offline file ASR via whisper.cpp. Parallel to App `WhisperEngine` (realtime path unchanged).
public final class WhisperFileTranscriber {
    public static let sampleRate = 16_000
    /// Offline file ASR can use long chunks (whisper audio ctx ~30s). Shorter
    /// realtime chunks stay in App `WhisperEngine` only.
    public static let chunkDuration: TimeInterval = 30.0
    public static let overlapDuration: TimeInterval = 2.0

    private var ctx: OpaquePointer?
    private let processingQueue = DispatchQueue(label: "scripta.whisper.file", qos: .userInitiated)
    private var isShuttingDown = false

    public private(set) var isLoaded = false
    public var language: String = "en"

    private var chunkSamples: Int { Int(Self.chunkDuration * Double(Self.sampleRate)) }
    private var overlapSamples: Int { Int(Self.overlapDuration * Double(Self.sampleRate)) }
    private var hopSamples: Int { chunkSamples - overlapSamples }

    public init() {}

    deinit {
        shutdown()
    }

    public func shutdown() {
        processingQueue.sync {
            guard !isShuttingDown else { return }
            isShuttingDown = true
            if let ctx {
                whisper_free(ctx)
                self.ctx = nil
            }
            isLoaded = false
            mplog("WhisperFileTranscriber: shut down")
        }
    }

    public func loadModel(at path: URL? = nil) throws {
        try processingQueue.sync {
            guard !isShuttingDown else { throw WhisperFileTranscriberError.shuttingDown }

            let modelPath = path ?? WhisperModelPaths.defaultModelPath
            guard FileManager.default.fileExists(atPath: modelPath.path) else {
                throw WhisperFileTranscriberError.modelNotFound(modelPath.path)
            }

            if let ctx {
                whisper_free(ctx)
                self.ctx = nil
                isLoaded = false
            }

            var params = whisper_context_default_params()
            params.use_gpu = true

            guard let newCtx = whisper_init_from_file_with_params(modelPath.path, params) else {
                throw WhisperFileTranscriberError.modelLoadFailed(modelPath.path)
            }

            ctx = newCtx
            isLoaded = true
            mplog("WhisperFileTranscriber: model loaded from \(modelPath.lastPathComponent)")
        }
    }

    public func transcribe(samples: [Float], language: String? = nil) throws -> [TranscriptSegment] {
        if let language {
            self.language = language
        }

        return try processingQueue.sync {
            guard !isShuttingDown else { throw WhisperFileTranscriberError.shuttingDown }
            guard let ctx, isLoaded else {
                throw WhisperFileTranscriberError.modelNotFound(WhisperModelPaths.defaultModelPath.path)
            }
            guard !samples.isEmpty else { return [] }

            var segments: [TranscriptSegment] = []
            var offset = 0
            let hop = max(hopSamples, 1)

            while offset < samples.count {
                let end = min(offset + chunkSamples, samples.count)
                let chunk = Array(samples[offset..<end])
                // Skip tiny trailing remnants (match realtime flush threshold spirit).
                if chunk.count <= Self.sampleRate / 2 && offset > 0 {
                    break
                }

                let chunkSegments = try Self.runWhisper(
                    ctx: ctx,
                    samples: chunk,
                    language: self.language,
                    timeOffsetSeconds: Double(offset) / Double(Self.sampleRate)
                )
                segments.append(contentsOf: chunkSegments)

                if end >= samples.count { break }
                offset += hop
            }

            return TranscriptOverlapDeduper.dedupe(segments)
        }
    }

    // MARK: - whisper_full (aligned with App WhisperEngine params)

    private static func runWhisper(
        ctx: OpaquePointer,
        samples: [Float],
        language: String,
        timeOffsetSeconds: Double
    ) throws -> [TranscriptSegment] {
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.print_realtime = false
        params.print_progress = false
        params.print_timestamps = false
        params.print_special = false
        params.no_context = true
        params.single_segment = false
        let langStr = strdup(language)
        params.language = UnsafePointer(langStr)
        params.n_threads = 4

        let result = samples.withUnsafeBufferPointer { buf in
            whisper_full(ctx, params, buf.baseAddress, Int32(buf.count))
        }
        free(langStr)

        guard result == 0 else {
            throw WhisperFileTranscriberError.inferenceFailed(result)
        }

        let nSegments = whisper_full_n_segments(ctx)
        var out: [TranscriptSegment] = []
        out.reserveCapacity(Int(nSegments))

        for i in 0..<nSegments {
            guard let segPtr = whisper_full_get_segment_text(ctx, i) else { continue }
            let text = String(cString: segPtr).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !isNoiseSegment(text) else { continue }

            let t0 = Double(whisper_full_get_segment_t0(ctx, i)) / 100.0
            let t1 = Double(whisper_full_get_segment_t1(ctx, i)) / 100.0
            out.append(
                TranscriptSegment(
                    start: timeOffsetSeconds + t0,
                    end: timeOffsetSeconds + t1,
                    text: text
                )
            )
        }
        return out
    }

    public static func isNoiseSegment(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { return true }
        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") { return true }
        let noisePatterns = ["music", "silence", "blank", "no speech", "thank you"]
        let lower = trimmed.lowercased()
        for p in noisePatterns where lower.contains(p) { return true }
        // Short hallucinated farewells common at chunk boundaries.
        if ["bye", "bye.", "see you", "see you.", "you"].contains(lower) { return true }
        return false
    }

    /// Exposed for unit tests: compute chunk offsets without running whisper.
    public static func chunkOffsets(sampleCount: Int) -> [Int] {
        guard sampleCount > 0 else { return [] }
        let chunk = Int(chunkDuration * Double(sampleRate))
        let overlap = Int(overlapDuration * Double(sampleRate))
        let hop = max(chunk - overlap, 1)
        var offsets: [Int] = []
        var offset = 0
        while offset < sampleCount {
            let remaining = sampleCount - offset
            if remaining <= sampleRate / 2 && offset > 0 { break }
            offsets.append(offset)
            if offset + chunk >= sampleCount { break }
            offset += hop
        }
        return offsets
    }
}
