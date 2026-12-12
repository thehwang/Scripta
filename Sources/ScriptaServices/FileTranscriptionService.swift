import Foundation
import ScriptaCore

public struct FileTranscriptionOutput: Codable, Equatable, Sendable {
    public var status: String
    public var input: String
    public var transcriptMarkdown: String
    public var transcriptJSON: String
    public var language: String
    public var engine: String
    public var segmentCount: Int

    public init(
        status: String = "completed",
        input: String,
        transcriptMarkdown: String,
        transcriptJSON: String,
        language: String,
        engine: String = "whisper.cpp",
        segmentCount: Int
    ) {
        self.status = status
        self.input = input
        self.transcriptMarkdown = transcriptMarkdown
        self.transcriptJSON = transcriptJSON
        self.language = language
        self.engine = engine
        self.segmentCount = segmentCount
    }
}

public enum FileTranscriptionServiceError: Error, LocalizedError {
    case pathNotFound(String)
    case notAFile(String)
    case outputExists(String)
    case writeFailed(String)
    case decode(AudioFileDecoderError)
    case whisper(WhisperFileTranscriberError)

    public var errorDescription: String? {
        switch self {
        case .pathNotFound(let path):
            return "Path not found: \(path)"
        case .notAFile(let path):
            return "Not a file: \(path)"
        case .outputExists(let path):
            return "Output already exists (pass --overwrite): \(path)"
        case .writeFailed(let path):
            return "Failed to write: \(path)"
        case .decode(let err):
            return err.errorDescription
        case .whisper(let err):
            return err.errorDescription
        }
    }

    public var exitCode: CLIExitCode {
        switch self {
        case .pathNotFound, .notAFile, .outputExists, .writeFailed:
            return .pathOrPermission
        case .decode:
            return .transcriptionFailed
        case .whisper(let err):
            switch err {
            case .modelNotFound, .modelLoadFailed:
                return .dependencyMissing
            case .inferenceFailed, .shuttingDown:
                return .transcriptionFailed
            }
        }
    }
}

public struct FileTranscriptionService {
    public var modelPath: URL?
    public var overwrite: Bool

    public init(modelPath: URL? = nil, overwrite: Bool = false) {
        self.modelPath = modelPath
        self.overwrite = overwrite
    }

    public func transcribe(
        input: URL,
        outputDirectory: URL?,
        recognitionLanguage: String
    ) throws -> FileTranscriptionOutput {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: input.path, isDirectory: &isDir) else {
            throw FileTranscriptionServiceError.pathNotFound(input.path)
        }
        guard !isDir.boolValue else {
            throw FileTranscriptionServiceError.notAFile(input.path)
        }

        let outDir = outputDirectory ?? input.deletingLastPathComponent()
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let stem = input.deletingPathExtension().lastPathComponent
        let mdURL = outDir.appendingPathComponent("\(stem)-transcript.md")
        let jsonURL = outDir.appendingPathComponent("\(stem)-transcript.json")

        if !overwrite {
            for url in [mdURL, jsonURL] where fm.fileExists(atPath: url.path) {
                throw FileTranscriptionServiceError.outputExists(url.path)
            }
        }

        let samples: [Float]
        do {
            samples = try AudioFileDecoder.decodeMono16k(url: input)
        } catch let err as AudioFileDecoderError {
            throw FileTranscriptionServiceError.decode(err)
        }

        let result: TranscriptionResult
        do {
            result = try transcribeSamples(
                samples,
                recognitionLanguage: recognitionLanguage,
                inputLabel: input.path,
                modelPath: modelPath
            )
        } catch let err as FileTranscriptionServiceError {
            throw err
        }

        let md = Self.markdown(from: result)
        let jsonData: Data
        do {
            jsonData = try JSONEncoder.pretty.encode(result)
        } catch {
            throw FileTranscriptionServiceError.writeFailed(jsonURL.path)
        }

        do {
            try md.write(to: mdURL, atomically: true, encoding: .utf8)
            try jsonData.write(to: jsonURL, options: .atomic)
        } catch {
            throw FileTranscriptionServiceError.writeFailed(mdURL.path)
        }

        return FileTranscriptionOutput(
            input: input.path,
            transcriptMarkdown: mdURL.path,
            transcriptJSON: jsonURL.path,
            language: recognitionLanguage,
            segmentCount: result.segments.count
        )
    }

    /// In-memory ASR for App session finalization (mixed mono PCM).
    public func transcribeSamples(
        _ samples: [Float],
        recognitionLanguage: String,
        inputLabel: String,
        modelPath: URL? = nil
    ) throws -> TranscriptionResult {
        let whisperLang = MeetingLanguage.whisperCode(from: recognitionLanguage)
        let transcriber = WhisperFileTranscriber()
        defer { transcriber.shutdown() }

        do {
            try transcriber.loadModel(at: modelPath ?? self.modelPath)
            let segments = try transcriber.transcribe(samples: samples, language: whisperLang)
            return TranscriptionResult(
                input: inputLabel,
                language: recognitionLanguage,
                engine: "whisper.cpp",
                segments: segments
            )
        } catch let err as WhisperFileTranscriberError {
            throw FileTranscriptionServiceError.whisper(err)
        }
    }

    public static func markdown(from result: TranscriptionResult) -> String {
        var lines: [String] = [
            "# Transcript",
            "",
            "- Input: `\(result.input)`",
            "- Engine: \(result.engine)",
            "- Language: \(result.language)",
            "",
        ]
        if result.segments.isEmpty {
            lines.append("_No speech detected._")
            lines.append("")
        } else {
            for seg in result.segments {
                let start = formatTimestamp(seg.start)
                let end = formatTimestamp(seg.end)
                lines.append("[\(start) → \(end)] \(seg.text)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }
}
