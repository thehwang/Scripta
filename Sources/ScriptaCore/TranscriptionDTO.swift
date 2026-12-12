import Foundation

public struct TranscriptSegment: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public struct TranscriptionResult: Codable, Equatable, Sendable {
    public var input: String
    public var language: String
    public var engine: String
    public var segments: [TranscriptSegment]
    public var text: String

    public init(
        input: String,
        language: String,
        engine: String = "whisper.cpp",
        segments: [TranscriptSegment],
        text: String? = nil
    ) {
        self.input = input
        self.language = language
        self.engine = engine
        self.segments = segments
        if let text {
            self.text = text
        } else {
            self.text = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
