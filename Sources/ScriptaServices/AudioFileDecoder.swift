import AVFoundation
import Foundation

public enum AudioFileDecoderError: Error, LocalizedError, Equatable {
    case fileNotFound(String)
    case unreadable(String)
    case emptyAudio
    case conversionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Audio file not found: \(path)"
        case .unreadable(let path):
            return "Unable to open audio file: \(path)"
        case .emptyAudio:
            return "Audio file contains no samples"
        case .conversionFailed(let reason):
            return "Audio conversion failed: \(reason)"
        }
    }
}

public enum AudioFileDecoder {
    public static let targetSampleRate: Double = 16_000

    /// Decode an audio file to 16 kHz mono float samples for whisper.cpp.
    public static func decodeMono16k(url: URL) throws -> [Float] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AudioFileDecoderError.fileNotFound(url.path)
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw AudioFileDecoderError.unreadable(url.path)
        }

        guard file.length > 0 else {
            throw AudioFileDecoderError.emptyAudio
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioFileDecoderError.conversionFailed("could not create 16 kHz mono format")
        }

        let sourceFormat = file.processingFormat
        let sourceFrameCount = AVAudioFrameCount(file.length)
        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceFrameCount) else {
            throw AudioFileDecoderError.conversionFailed("could not allocate source buffer")
        }
        try file.read(into: sourceBuffer)
        guard sourceBuffer.frameLength > 0 else {
            throw AudioFileDecoderError.emptyAudio
        }

        if sourceFormat.sampleRate == targetSampleRate,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32,
           let channel = sourceBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(sourceBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AudioFileDecoderError.conversionFailed("unsupported source format")
        }

        let ratio = targetSampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(sourceBuffer.frameLength) * ratio) + 256
        guard let targetBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(capacity, 1)) else {
            throw AudioFileDecoderError.conversionFailed("could not allocate target buffer")
        }

        var samples: [Float] = []
        samples.reserveCapacity(Int(capacity))

        var fed = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if fed {
                outStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        while true {
            targetBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: targetBuffer, error: &error, withInputFrom: inputBlock)
            if let error {
                throw AudioFileDecoderError.conversionFailed(error.localizedDescription)
            }

            if targetBuffer.frameLength > 0, let channel = targetBuffer.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(targetBuffer.frameLength)))
            }

            if status == .endOfStream || status == .error {
                if status == .error {
                    throw AudioFileDecoderError.conversionFailed("converter returned error status")
                }
                break
            }
            if status == .haveData && targetBuffer.frameLength == 0 && fed {
                break
            }
        }

        guard !samples.isEmpty else {
            throw AudioFileDecoderError.emptyAudio
        }
        return samples
    }
}
