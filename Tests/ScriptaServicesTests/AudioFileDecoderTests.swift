import AVFoundation
import Foundation
import ScriptaCore
import ScriptaServices
import XCTest

final class AudioFileDecoderTests: XCTestCase {
    func testDecodeMissingFile() {
        let url = URL(fileURLWithPath: "/tmp/scripta-missing-\(UUID().uuidString).wav")
        XCTAssertThrowsError(try AudioFileDecoder.decodeMono16k(url: url)) { error in
            guard let err = error as? AudioFileDecoderError else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(err, .fileNotFound(url.path))
        }
    }

    func testDecodeSynthetic16kMonoWav() throws {
        let url = try writeSyntheticWav(sampleRate: 16_000, durationSeconds: 0.25, frequency: 440)
        defer { try? FileManager.default.removeItem(at: url) }

        let samples = try AudioFileDecoder.decodeMono16k(url: url)
        let expected = Int(0.25 * 16_000)
        XCTAssertEqual(samples.count, expected, accuracy: 32)
        XCTAssertTrue(samples.contains { abs($0) > 0.01 })
    }

    func testDecodeResamplesFrom44k() throws {
        let url = try writeSyntheticWav(sampleRate: 44_100, durationSeconds: 0.2, frequency: 220)
        defer { try? FileManager.default.removeItem(at: url) }

        let samples = try AudioFileDecoder.decodeMono16k(url: url)
        let expected = Int(0.2 * 16_000)
        XCTAssertEqual(samples.count, expected, accuracy: 64)
    }

    func testChunkOffsets() {
        XCTAssertEqual(WhisperFileTranscriber.chunkOffsets(sampleCount: 0), [])

        // 30s chunk, 2s overlap → hop 28s
        let oneChunk = WhisperFileTranscriber.sampleRate * 30
        XCTAssertEqual(WhisperFileTranscriber.chunkOffsets(sampleCount: oneChunk), [0])

        let span = WhisperFileTranscriber.sampleRate * 50
        let hop = WhisperFileTranscriber.sampleRate * 28
        XCTAssertEqual(WhisperFileTranscriber.chunkOffsets(sampleCount: span), [0, hop])
    }

    func testNoiseFilter() {
        XCTAssertTrue(WhisperFileTranscriber.isNoiseSegment("[music]"))
        XCTAssertTrue(WhisperFileTranscriber.isNoiseSegment("(silence)"))
        XCTAssertTrue(WhisperFileTranscriber.isNoiseSegment("thank you"))
        XCTAssertFalse(WhisperFileTranscriber.isNoiseSegment("Let's review the roadmap"))
    }

    func testFormatTimestamp() {
        XCTAssertEqual(FileTranscriptionService.formatTimestamp(65), "1:05")
        XCTAssertEqual(FileTranscriptionService.formatTimestamp(3661), "1:01:01")
    }

    func testWhisperModelPathsStable() {
        XCTAssertEqual(WhisperModelPaths.defaultModelName, "ggml-base.bin")
        XCTAssertTrue(WhisperModelPaths.defaultModelPath.path.hasSuffix("Scripta/models/ggml-base.bin"))
    }

    // MARK: - helpers

    private func writeSyntheticWav(sampleRate: Double, durationSeconds: Double, frequency: Double) throws -> URL {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let frameCount = AVAudioFrameCount(durationSeconds * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount

        let channel = buffer.floatChannelData![0]
        for i in 0..<Int(frameCount) {
            let t = Double(i) / sampleRate
            channel[i] = Float(0.2 * sin(2.0 * Double.pi * frequency * t))
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("scripta-test-\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

private extension XCTest {
    func XCTAssertEqual(_ expression: Int, _ expected: Int, accuracy: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(abs(expression - expected), accuracy, file: file, line: line)
    }
}
