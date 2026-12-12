import Foundation
import ScriptaCore

struct SessionMetadata: Codable {
    let date: Date
    let duration: TimeInterval
    var entryCount: Int
    let language: String
    var hasSummary: Bool
    let hasAudio: Bool
    var title: String?
    var scheduledRecordingId: String?
    var transcriptStatus: String?
    var transcriptEngine: String?

    init(
        date: Date,
        duration: TimeInterval,
        entryCount: Int,
        language: String,
        hasSummary: Bool,
        hasAudio: Bool,
        title: String? = nil,
        scheduledRecordingId: String? = nil,
        transcriptStatus: String? = nil,
        transcriptEngine: String? = nil
    ) {
        self.date = date
        self.duration = duration
        self.entryCount = entryCount
        self.language = language
        self.hasSummary = hasSummary
        self.hasAudio = hasAudio
        self.title = title
        self.scheduledRecordingId = scheduledRecordingId
        self.transcriptStatus = transcriptStatus
        self.transcriptEngine = transcriptEngine
    }
}

struct MeetingSession: Identifiable {
    let id: String
    let folderURL: URL
    let date: Date
    let duration: TimeInterval
    let entryCount: Int
    let language: String
    let hasSummary: Bool
    let hasAudio: Bool
    let title: String?
    let transcriptStatus: SessionTranscriptStatus?

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return displayDate
    }

    var displayDate: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: date)
    }

    var durationText: String {
        let m = Int(duration) / 60
        let s = Int(duration) % 60
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    /// History/Chat/Summary only use Final Whisper archives (legacy nil = pre-status sessions with transcript.md).
    var hasFinalTranscript: Bool {
        switch transcriptStatus {
        case .final, .none:
            return true
        case .finalizing, .finalFailed:
            return false
        }
    }

    var transcriptStatusLabel: String {
        switch transcriptStatus {
        case .final, .none:
            return "Final"
        case .finalizing:
            return "Finalizing"
        case .finalFailed:
            return "Final failed"
        }
    }
}

final class MeetingStore: ObservableObject {
    @Published var sessions: [MeetingSession] = []

    private let baseDir: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        self.baseDir = docs.appendingPathComponent("ScriptaScripts", isDirectory: true)
    }

    func loadSessions() {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            sessions = []
            return
        }

        let parsed: [MeetingSession] = contents.compactMap { folderURL in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }

            let transcriptURL = folderURL.appendingPathComponent("transcript.md")
            let metaURL = folderURL.appendingPathComponent("session.json")
            let hasTranscript = fm.fileExists(atPath: transcriptURL.path)
            let hasMeta = fm.fileExists(atPath: metaURL.path)
            guard hasTranscript || hasMeta else { return nil }

            if hasMeta, let metaData = try? Data(contentsOf: metaURL) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let meta = try? decoder.decode(SessionMetadata.self, from: metaData) {
                    let status = meta.transcriptStatus.flatMap(SessionTranscriptStatus.init(rawValue:))
                    return MeetingSession(
                        id: folderURL.lastPathComponent,
                        folderURL: folderURL,
                        date: meta.date,
                        duration: meta.duration,
                        entryCount: meta.entryCount,
                        language: meta.language,
                        hasSummary: meta.hasSummary,
                        hasAudio: meta.hasAudio,
                        title: meta.title,
                        transcriptStatus: status
                    )
                }
            }

            guard hasTranscript else { return nil }

            let date = parseDateFromFolderName(folderURL.lastPathComponent) ?? Date()
            let summaryExists = fm.fileExists(atPath: folderURL.appendingPathComponent("summary.md").path)
            let audioExists = fm.fileExists(atPath: folderURL.appendingPathComponent("audio-mic.m4a").path)
                || fm.fileExists(atPath: folderURL.appendingPathComponent("audio-system.m4a").path)
            let entryCount = countTranscriptEntries(at: transcriptURL)

            return MeetingSession(
                id: folderURL.lastPathComponent,
                folderURL: folderURL,
                date: date,
                duration: 0,
                entryCount: entryCount,
                language: "en-US",
                hasSummary: summaryExists,
                hasAudio: audioExists,
                title: nil,
                transcriptStatus: .final
            )
        }

        sessions = parsed.sorted { $0.date > $1.date }
    }

    func loadTranscript(for session: MeetingSession) -> String {
        guard session.hasFinalTranscript else { return "" }
        let url = session.folderURL.appendingPathComponent("transcript.md")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    func loadSummary(for session: MeetingSession) -> String? {
        let url = session.folderURL.appendingPathComponent("summary.md")
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func deleteSession(_ session: MeetingSession) {
        try? FileManager.default.removeItem(at: session.folderURL)
        sessions.removeAll { $0.id == session.id }
    }

    func searchSessions(query: String) -> [MeetingSession] {
        guard !query.isEmpty else { return sessions }
        let lower = query.lowercased()
        return sessions.filter { session in
            if session.displayTitle.lowercased().contains(lower) { return true }
            if session.displayDate.lowercased().contains(lower) { return true }
            let transcript = loadTranscript(for: session)
            return transcript.lowercased().contains(lower)
        }
    }

    private func parseDateFromFolderName(_ name: String) -> Date? {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return fmt.date(from: name)
    }

    private func countTranscriptEntries(at url: URL) -> Int {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        // Final Whisper: `[0:25 → 0:29] text`; legacy live export: `[HH:mm:ss] Speaker: text`
        return content.components(separatedBy: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("[") && trimmed.contains("]")
        }.count
    }
}
