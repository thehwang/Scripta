import Foundation

/// Persisted on `session.json`. Live captions are never written to disk.
public enum SessionTranscriptStatus: String, Codable, Sendable {
    case finalizing
    case final
    case finalFailed
}
