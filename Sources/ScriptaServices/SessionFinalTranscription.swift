import Foundation
import ScriptaCore

public enum SessionFinalTranscriptionError: Error, LocalizedError {
    case noAudio
    case decode(AudioFileDecoderError)
    case whisper(WhisperFileTranscriberError)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noAudio:
            return "No session audio available for final transcription."
        case .decode(let err):
            return err.errorDescription
        case .whisper(let err):
            return err.errorDescription
        case .writeFailed(let path):
            return "Failed to write final transcript at \(path)"
        }
    }
}

/// App stop-recording path: decode mic/system audio, mix to mono, Whisper file ASR.
public enum SessionFinalTranscription {
    public static func transcribeMixed(
        micURL: URL?,
        systemURL: URL?,
        recognitionLanguage: String,
        modelPath: URL? = nil
    ) throws -> TranscriptionResult {
        let micSamples = try decodeOptional(micURL)
        let systemSamples = try decodeOptional(systemURL)

        let mixed: [Float]
        switch (micSamples.isEmpty, systemSamples.isEmpty) {
        case (true, true):
            throw SessionFinalTranscriptionError.noAudio
        case (false, true):
            mixed = micSamples
        case (true, false):
            mixed = systemSamples
        case (false, false):
            mixed = AudioMonoMixer.mix(primary: micSamples, secondary: systemSamples)
        }

        let label: String
        if micURL != nil, systemURL != nil {
            label = "mixed:\(micURL!.lastPathComponent)+\(systemURL!.lastPathComponent)"
        } else if let micURL {
            label = micURL.path
        } else if let systemURL {
            label = systemURL.path
        } else {
            label = "mixed-audio"
        }

        do {
            return try FileTranscriptionService().transcribeSamples(
                mixed,
                recognitionLanguage: recognitionLanguage,
                inputLabel: label,
                modelPath: modelPath
            )
        } catch let err as FileTranscriptionServiceError {
            switch err {
            case .whisper(let whisperErr):
                throw SessionFinalTranscriptionError.whisper(whisperErr)
            case .decode(let decodeErr):
                throw SessionFinalTranscriptionError.decode(decodeErr)
            case .pathNotFound, .notAFile, .outputExists, .writeFailed:
                throw SessionFinalTranscriptionError.writeFailed(err.localizedDescription ?? "transcription failed")
            }
        }
    }

    public static func writeFinalArtifacts(
        result: TranscriptionResult,
        to sessionDir: URL
    ) throws {
        let mdURL = sessionDir.appendingPathComponent("transcript.md")
        let jsonURL = sessionDir.appendingPathComponent("transcript.json")
        let md = FileTranscriptionService.markdown(from: result)
        let jsonData: Data
        do {
            jsonData = try JSONEncoder.prettySorted.encode(result)
        } catch {
            throw SessionFinalTranscriptionError.writeFailed(jsonURL.path)
        }

        do {
            try md.write(to: mdURL, atomically: true, encoding: .utf8)
            try jsonData.write(to: jsonURL, options: .atomic)
        } catch {
            throw SessionFinalTranscriptionError.writeFailed(mdURL.path)
        }
    }

    private static func decodeOptional(_ url: URL?) throws -> [Float] {
        guard let url else { return [] }
        do {
            return try AudioFileDecoder.decodeMono16k(url: url)
        } catch let err as AudioFileDecoderError {
            throw SessionFinalTranscriptionError.decode(err)
        }
    }
}

private extension JSONEncoder {
    static var prettySorted: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }
}
