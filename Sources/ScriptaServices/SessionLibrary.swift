import Foundation
import ScriptaCore

public enum SessionLibraryError: Error, LocalizedError {
    case notFound(String)
    case unreadable(String)
    case outputExists(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let id):
            return "Session not found: \(id)"
        case .unreadable(let path):
            return "Cannot read sessions at \(path)"
        case .outputExists(let path):
            return "Output already exists (pass --overwrite): \(path)"
        case .writeFailed(let path):
            return "Failed to write export: \(path)"
        }
    }

    public var exitCode: CLIExitCode {
        switch self {
        case .notFound, .unreadable, .outputExists, .writeFailed:
            return .pathOrPermission
        }
    }
}

/// Read-only view of App history under `~/Documents/ScriptaScripts/`.
public struct SessionLibrary: Sendable {
    public let root: URL

    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
            self.root = docs.appendingPathComponent("ScriptaScripts", isDirectory: true)
        }
    }

    public func list(limit: Int? = nil) throws -> [StoredSession] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        let folders: [URL]
        do {
            folders = try fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SessionLibraryError.unreadable(root.path)
        }

        var sessions: [StoredSession] = []
        for folder in folders {
            var dirFlag: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &dirFlag), dirFlag.boolValue else { continue }
            let transcript = folder.appendingPathComponent("transcript.md")
            guard fm.fileExists(atPath: transcript.path) else { continue }
            sessions.append(Self.describe(folder: folder))
        }
        sessions.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        if let limit, limit > 0, sessions.count > limit {
            return Array(sessions.prefix(limit))
        }
        return sessions
    }

    public func find(id: String) throws -> StoredSession {
        let session = try list(limit: nil).first { $0.id == id }
        guard let session else { throw SessionLibraryError.notFound(id) }
        return session
    }

    /// Copy text artifacts into `outputDirectory`. Audio stays in place unless `includeAudio`.
    public func export(
        id: String,
        outputDirectory: URL,
        overwrite: Bool,
        includeAudio: Bool
    ) throws -> StoredSessionExport {
        let session = try find(id: id)
        let fm = FileManager.default
        let dest = outputDirectory.appendingPathComponent(session.id, isDirectory: true)
        if fm.fileExists(atPath: dest.path) {
            if !overwrite {
                throw SessionLibraryError.outputExists(dest.path)
            }
            try? fm.removeItem(at: dest)
        }
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        } catch {
            throw SessionLibraryError.writeFailed(dest.path)
        }

        var copied: [String] = []
        let sourceFolder = URL(fileURLWithPath: session.folder)
        let textNames = ["transcript.md", "transcript-bilingual.md", "summary.md", "session.json"]
        for name in textNames {
            let src = sourceFolder.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else { continue }
            let dst = dest.appendingPathComponent(name)
            do {
                try fm.copyItem(at: src, to: dst)
                copied.append(dst.path)
            } catch {
                throw SessionLibraryError.writeFailed(dst.path)
            }
        }
        if includeAudio {
            for name in ["audio-mic.m4a", "audio-system.m4a"] {
                let src = sourceFolder.appendingPathComponent(name)
                guard fm.fileExists(atPath: src.path) else { continue }
                let dst = dest.appendingPathComponent(name)
                do {
                    try fm.copyItem(at: src, to: dst)
                    copied.append(dst.path)
                } catch {
                    throw SessionLibraryError.writeFailed(dst.path)
                }
            }
        }

        return StoredSessionExport(session: session, destination: dest.path, copied: copied)
    }

    // MARK: - describe

    static func describe(folder: URL) -> StoredSession {
        let fm = FileManager.default
        let id = folder.lastPathComponent
        let metaURL = folder.appendingPathComponent("session.json")
        var meta: SessionFileMetadata?
        if let data = try? Data(contentsOf: metaURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            meta = try? decoder.decode(SessionFileMetadata.self, from: data)
        }

        let transcript = folder.appendingPathComponent("transcript.md")
        let summary = folder.appendingPathComponent("summary.md")
        let bilingual = folder.appendingPathComponent("transcript-bilingual.md")
        let mic = folder.appendingPathComponent("audio-mic.m4a")
        let system = folder.appendingPathComponent("audio-system.m4a")

        let date = meta?.date ?? parseFolderDate(id)
        let hasSummary = meta?.hasSummary ?? fm.fileExists(atPath: summary.path)
        let hasAudio = meta?.hasAudio
            ?? (fm.fileExists(atPath: mic.path) || fm.fileExists(atPath: system.path))

        return StoredSession(
            id: id,
            folder: folder.path,
            date: date,
            duration: meta?.duration ?? 0,
            entryCount: meta?.entryCount ?? 0,
            language: meta?.language ?? "en-US",
            title: meta?.title,
            hasSummary: hasSummary || fm.fileExists(atPath: summary.path),
            hasAudio: hasAudio,
            transcript: fm.fileExists(atPath: transcript.path) ? transcript.path : nil,
            transcriptBilingual: fm.fileExists(atPath: bilingual.path) ? bilingual.path : nil,
            summary: fm.fileExists(atPath: summary.path) ? summary.path : nil,
            audioMic: fm.fileExists(atPath: mic.path) ? mic.path : nil,
            audioSystem: fm.fileExists(atPath: system.path) ? system.path : nil
        )
    }

    static func parseFolderDate(_ name: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.date(from: name)
    }
}

public struct StoredSession: Codable, Equatable, Sendable {
    public var id: String
    public var folder: String
    public var date: Date?
    public var duration: TimeInterval
    public var entryCount: Int
    public var language: String
    public var title: String?
    public var hasSummary: Bool
    public var hasAudio: Bool
    public var transcript: String?
    public var transcriptBilingual: String?
    public var summary: String?
    public var audioMic: String?
    public var audioSystem: String?

    public init(
        id: String,
        folder: String,
        date: Date?,
        duration: TimeInterval,
        entryCount: Int,
        language: String,
        title: String?,
        hasSummary: Bool,
        hasAudio: Bool,
        transcript: String?,
        transcriptBilingual: String?,
        summary: String?,
        audioMic: String?,
        audioSystem: String?
    ) {
        self.id = id
        self.folder = folder
        self.date = date
        self.duration = duration
        self.entryCount = entryCount
        self.language = language
        self.title = title
        self.hasSummary = hasSummary
        self.hasAudio = hasAudio
        self.transcript = transcript
        self.transcriptBilingual = transcriptBilingual
        self.summary = summary
        self.audioMic = audioMic
        self.audioSystem = audioSystem
    }

    public func jsonObject() -> [String: Any] {
        // list()/export only surface sessions with transcript.md (Final Whisper archive).
        var obj: [String: Any] = [
            "id": id,
            "folder": folder,
            "duration": duration,
            "entry_count": entryCount,
            "language": language,
            "has_summary": hasSummary,
            "has_audio": hasAudio,
            "transcript_status": "final",
        ]
        if let title, !title.isEmpty { obj["title"] = title }
        if let date {
            obj["date"] = ISO8601DateFormatter().string(from: date)
        }
        if let transcript { obj["transcript"] = transcript }
        if let transcriptBilingual { obj["transcript_bilingual"] = transcriptBilingual }
        if let summary { obj["summary"] = summary }
        if let audioMic { obj["audio_mic"] = audioMic }
        if let audioSystem { obj["audio_system"] = audioSystem }
        return obj
    }
}

public struct StoredSessionExport: Sendable {
    public var session: StoredSession
    public var destination: String
    public var copied: [String]
}

private struct SessionFileMetadata: Codable {
    var date: Date?
    var duration: TimeInterval?
    var entryCount: Int?
    var language: String?
    var hasSummary: Bool?
    var hasAudio: Bool?
    var title: String?
    var scheduledRecordingId: String?
}
