import Foundation
import ScriptaCore
import ScriptaServices

@main
enum ScriptaCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let code = run(args: args)
        exit(code.rawValue)
    }

    static func run(args: [String]) -> CLIExitCode {
        guard let command = args.first else {
            printUsage(to: stderr)
            return .invalidArguments
        }

        switch command {
        case "doctor":
            return runDoctor(Array(args.dropFirst()))
        case "transcribe":
            return runTranscribe(Array(args.dropFirst()))
        case "summarize":
            return runSummarize(Array(args.dropFirst()))
        case "process":
            return runProcess(Array(args.dropFirst()))
        case "session":
            return runSession(Array(args.dropFirst()))
        case "self-test":
            return runSelfTest()
        case "-h", "--help", "help":
            printUsage(to: stdout)
            return .success
        default:
            fputs("Unknown command: \(command)\n", stderr)
            printUsage(to: stderr)
            return .invalidArguments
        }
    }

    // MARK: - doctor

    static func runDoctor(_ args: [String]) -> CLIExitCode {
        let opts = parseFlags(args)
        if !opts.unknown.isEmpty {
            fputs("Unknown option(s): \(opts.unknown.joined(separator: ", "))\n", stderr)
            return .invalidArguments
        }

        let modelPath = WhisperModelPaths.defaultModelPath
        let modelOK = WhisperModelPaths.isModelDownloaded
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

        let ollama = OllamaSummaryService()
        let ollamaOK = runAsync { await ollama.isReachable() }
        var installed: [String] = []
        if ollamaOK {
            installed = (try? runAsyncThrowing { try await ollama.listModelNames() }) ?? []
        }
        let defaultModel = OllamaSummaryService.defaultModel
        let hasDefault = installed.contains(where: { $0 == defaultModel || $0.hasPrefix(defaultModel + ":") || $0.hasPrefix(defaultModel) })

        let status: String
        if modelOK && ollamaOK {
            status = "ok"
        } else if modelOK || ollamaOK {
            status = "degraded"
        } else {
            status = "failed"
        }

        let payload: [String: Any] = [
            "status": status,
            "macos": osVersion,
            "whisper": [
                "engine": "whisper.cpp",
                "model_name": WhisperModelPaths.defaultModelName,
                "model_path": modelPath.path,
                "present": modelOK,
            ] as [String: Any],
            "ollama": [
                "reachable": ollamaOK,
                "base_url": OllamaSummaryService.defaultBaseURL.absoluteString,
                "default_model": defaultModel,
                "default_model_present": hasDefault,
                "models": installed,
            ] as [String: Any],
            "privacy": [
                "audio_uploaded": false,
                "transcript_uploaded": false,
            ],
        ]

        if opts.formatJSON {
            printJSON(payload)
        } else {
            print("Scripta doctor")
            print("  macOS: \(osVersion)")
            print("  whisper.cpp model: \(modelOK ? "found" : "MISSING")")
            print("  path: \(modelPath.path)")
            print("  ollama: \(ollamaOK ? "reachable" : "UNREACHABLE")")
            if ollamaOK {
                print("  default model \(defaultModel): \(hasDefault ? "found" : "not installed")")
            }
        }

        // Whisper is required for file ASR; Ollama absence is reported but does not
        // fail doctor so `transcribe`-only workflows still clear the gate.
        return modelOK ? .success : .dependencyMissing
    }

    // MARK: - transcribe

    static func runTranscribe(_ args: [String]) -> CLIExitCode {
        let opts = parseFlags(args)
        if opts.positional.isEmpty {
            fputs("Usage: scripta transcribe <audio> [--language en-US] [--output dir] [--overwrite]\n", stderr)
            return .invalidArguments
        }
        if opts.positional.count > 1 {
            fputs("Expected a single audio path, got: \(opts.positional.joined(separator: ", "))\n", stderr)
            return .invalidArguments
        }
        if !opts.unknown.isEmpty {
            fputs("Unknown option(s): \(opts.unknown.joined(separator: ", "))\n", stderr)
            return .invalidArguments
        }

        let input = URL(fileURLWithPath: opts.positional[0]).standardizedFileURL
        let outputDir = opts.output.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let language = opts.language ?? "en-US"

        let service = FileTranscriptionService(overwrite: opts.overwrite)
        do {
            let result = try service.transcribe(
                input: input,
                outputDirectory: outputDir,
                recognitionLanguage: language
            )
            printJSON([
                "status": result.status,
                "input": result.input,
                "transcript": result.transcriptMarkdown,
                "transcript_json": result.transcriptJSON,
                "language": result.language,
                "processing": [
                    "engine": result.engine,
                    "segment_count": result.segmentCount,
                ] as [String: Any],
                "privacy": [
                    "audio_uploaded": false,
                    "transcript_uploaded": false,
                ],
            ])
            return .success
        } catch let err as FileTranscriptionServiceError {
            fputs("transcribe failed: \(err.localizedDescription)\n", stderr)
            return err.exitCode
        } catch {
            fputs("transcribe failed: \(error.localizedDescription)\n", stderr)
            return .transcriptionFailed
        }
    }

    // MARK: - summarize

    static func runSummarize(_ args: [String]) -> CLIExitCode {
        let opts = parseFlags(args)
        if opts.positional.isEmpty {
            fputs("Usage: scripta summarize <transcript.md|json> [--model qwen2.5:3b] [--language en-US] [--output dir] [--overwrite]\n", stderr)
            return .invalidArguments
        }
        if opts.positional.count > 1 {
            fputs("Expected a single transcript path\n", stderr)
            return .invalidArguments
        }
        if !opts.unknown.isEmpty {
            fputs("Unknown option(s): \(opts.unknown.joined(separator: ", "))\n", stderr)
            return .invalidArguments
        }

        let input = URL(fileURLWithPath: opts.positional[0]).standardizedFileURL
        let outputDir = opts.output.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let language = opts.language ?? "en-US"
        let model = opts.model ?? OllamaSummaryService.defaultModel

        let service = OllamaSummaryService(overwrite: opts.overwrite)
        do {
            let (result, outURL) = try runAsyncThrowing {
                try await service.summarizeFile(
                    input: input,
                    outputDirectory: outputDir,
                    model: model,
                    recognitionLanguage: language
                )
            }
            printJSON([
                "status": "completed",
                "input": result.input,
                "summary": outURL.path,
                "language": result.language,
                "processing": [
                    "summary_provider": result.provider,
                    "model": result.model,
                ] as [String: Any],
                "privacy": [
                    "audio_uploaded": false,
                    "transcript_uploaded": false,
                ],
            ])
            return .success
        } catch let err as OllamaSummaryError {
            fputs("summarize failed: \(err.localizedDescription)\n", stderr)
            return err.exitCode
        } catch {
            fputs("summarize failed: \(error.localizedDescription)\n", stderr)
            return .ollamaFailed
        }
    }

    // MARK: - process

    static func runProcess(_ args: [String]) -> CLIExitCode {
        let opts = parseFlags(args)
        if opts.positional.isEmpty {
            fputs("Usage: scripta process <audio> [--language en-US] [--model qwen2.5:3b] [--output dir] [--overwrite]\n", stderr)
            return .invalidArguments
        }
        if opts.positional.count > 1 {
            fputs("Expected a single audio path\n", stderr)
            return .invalidArguments
        }
        if !opts.unknown.isEmpty {
            fputs("Unknown option(s): \(opts.unknown.joined(separator: ", "))\n", stderr)
            return .invalidArguments
        }

        let input = URL(fileURLWithPath: opts.positional[0]).standardizedFileURL
        let outputDir = (opts.output.map { URL(fileURLWithPath: $0).standardizedFileURL })
            ?? input.deletingLastPathComponent()
        let language = opts.language ?? "en-US"
        let model = opts.model ?? OllamaSummaryService.defaultModel

        let txn = FileTranscriptionService(overwrite: opts.overwrite)
        let summaryService = OllamaSummaryService(overwrite: opts.overwrite)

        do {
            let transcript = try txn.transcribe(
                input: input,
                outputDirectory: outputDir,
                recognitionLanguage: language
            )
            let transcriptURL = URL(fileURLWithPath: transcript.transcriptJSON)
            let (summary, summaryURL) = try runAsyncThrowing {
                try await summaryService.summarizeFile(
                    input: transcriptURL,
                    outputDirectory: outputDir,
                    model: model,
                    recognitionLanguage: language
                )
            }

            let reportURL = outputDir.appendingPathComponent(
                "\(input.deletingPathExtension().lastPathComponent)-meeting-report.md"
            )
            if !opts.overwrite, FileManager.default.fileExists(atPath: reportURL.path) {
                fputs("process failed: output exists \(reportURL.path)\n", stderr)
                return .pathOrPermission
            }
            let report = """
            # Meeting report

            - Input: `\(input.path)`
            - Transcript: `\(transcript.transcriptMarkdown)`
            - Summary: `\(summaryURL.path)`
            - ASR: \(transcript.engine)
            - Summary model: \(summary.model)

            ## Summary

            \(summary.summary)
            """
            try report.write(to: reportURL, atomically: true, encoding: .utf8)

            printJSON([
                "status": "completed",
                "input": input.path,
                "transcript": transcript.transcriptMarkdown,
                "transcript_json": transcript.transcriptJSON,
                "summary": summaryURL.path,
                "report": reportURL.path,
                "processing": [
                    "engine": transcript.engine,
                    "summary_provider": "ollama",
                    "model": model,
                    "segment_count": transcript.segmentCount,
                ] as [String: Any],
                "privacy": [
                    "audio_uploaded": false,
                    "transcript_uploaded": false,
                ],
            ])
            return .success
        } catch let err as FileTranscriptionServiceError {
            fputs("process failed (transcribe): \(err.localizedDescription)\n", stderr)
            return err.exitCode
        } catch let err as OllamaSummaryError {
            fputs("process failed (summarize): \(err.localizedDescription)\n", stderr)
            return err.exitCode
        } catch {
            fputs("process failed: \(error.localizedDescription)\n", stderr)
            return .transcriptionFailed
        }
    }

    // MARK: - session

    static func runSession(_ args: [String]) -> CLIExitCode {
        guard let sub = args.first else {
            fputs("Usage: scripta session list [--limit N]\n       scripta session export <id> [--output dir] [--overwrite] [--include-audio]\n", stderr)
            return .invalidArguments
        }
        switch sub {
        case "list":
            return runSessionList(Array(args.dropFirst()))
        case "export":
            return runSessionExport(Array(args.dropFirst()))
        default:
            fputs("Unknown session command: \(sub)\n", stderr)
            return .invalidArguments
        }
    }

    static func runSessionList(_ args: [String]) -> CLIExitCode {
        let opts = parseFlags(args)
        if !opts.positional.isEmpty || !opts.unknown.isEmpty {
            fputs("Usage: scripta session list [--limit N]\n", stderr)
            return .invalidArguments
        }
        let library = SessionLibrary()
        do {
            let allCount = try library.list(limit: nil).count
            let shown = try library.list(limit: opts.limit)
            printJSON([
                "status": "ok",
                "root": library.root.path,
                "total": allCount,
                "shown": shown.count,
                "sessions": shown.map { $0.jsonObject() },
                "privacy": [
                    "audio_uploaded": false,
                    "transcript_uploaded": false,
                ],
            ])
            return .success
        } catch let err as SessionLibraryError {
            fputs("session list failed: \(err.localizedDescription)\n", stderr)
            return err.exitCode
        } catch {
            fputs("session list failed: \(error.localizedDescription)\n", stderr)
            return .pathOrPermission
        }
    }

    static func runSessionExport(_ args: [String]) -> CLIExitCode {
        let opts = parseFlags(args)
        if opts.positional.count != 1 || !opts.unknown.isEmpty {
            fputs("Usage: scripta session export <id> [--output dir] [--overwrite] [--include-audio]\n", stderr)
            return .invalidArguments
        }
        let id = opts.positional[0]
        let library = SessionLibrary()
        do {
            if let output = opts.output {
                let dir = URL(fileURLWithPath: output).standardizedFileURL
                let exported = try library.export(
                    id: id,
                    outputDirectory: dir,
                    overwrite: opts.overwrite,
                    includeAudio: opts.includeAudio
                )
                printJSON([
                    "status": "exported",
                    "destination": exported.destination,
                    "copied": exported.copied,
                    "session": exported.session.jsonObject(),
                    "privacy": [
                        "audio_uploaded": false,
                        "transcript_uploaded": false,
                    ],
                ])
            } else {
                let session = try library.find(id: id)
                printJSON([
                    "status": "ok",
                    "session": session.jsonObject(),
                    "privacy": [
                        "audio_uploaded": false,
                        "transcript_uploaded": false,
                    ],
                ])
            }
            return .success
        } catch let err as SessionLibraryError {
            fputs("session export failed: \(err.localizedDescription)\n", stderr)
            return err.exitCode
        } catch {
            fputs("session export failed: \(error.localizedDescription)\n", stderr)
            return .pathOrPermission
        }
    }

    // MARK: - self-test (no XCTest / Xcode required)

    static func runSelfTest() -> CLIExitCode {
        var failures = 0
        func expect(_ cond: Bool, _ msg: String) {
            if !cond {
                fputs("FAIL: \(msg)\n", stderr)
                failures += 1
            } else {
                fputs("ok: \(msg)\n", stderr)
            }
        }

        let stripped = TranscriptOverlapDeduper.stripOverlapPrefix(
            previous: "you can basically see who are the most active users",
            next: "who are the most active users who are the most active companies"
        )
        expect(stripped == "who are the most active companies", "strip overlap prefix")

        let collapsed = TranscriptOverlapDeduper.collapseInternalRepetition(
            "who are the most active users who are the most active users"
        )
        expect(collapsed == "who are the most active users", "collapse internal repetition")

        let segments = [
            TranscriptSegment(start: 0, end: 4, text: "all the change logs written in GCS"),
            TranscriptSegment(start: 3.5, end: 7, text: "all the change logs written in GCS"),
            TranscriptSegment(start: 6.5, end: 10, text: "and then this is the UI on top of this"),
        ]
        let deduped = TranscriptOverlapDeduper.dedupe(segments)
        expect(deduped.count == 2, "dedupe drops exact echo (\(deduped.count) segs)")

        let hop = WhisperFileTranscriber.sampleRate * 28
        let offsets = WhisperFileTranscriber.chunkOffsets(sampleCount: WhisperFileTranscriber.sampleRate * 50)
        expect(offsets == [0, hop], "30s/2s chunk offsets")

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("scripta-session-selftest-\(UUID().uuidString)", isDirectory: true)
        let folder = tempRoot.appendingPathComponent("2026-01-02_03-04-05", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? "hello transcript".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        let meta = """
        {"date":"2026-01-02T09:04:05Z","duration":12,"entryCount":1,"language":"en-US","hasSummary":false,"hasAudio":false,"title":"Standup"}
        """
        try? meta.write(to: folder.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)
        let listed = (try? SessionLibrary(root: tempRoot).list(limit: nil)) ?? []
        expect(listed.count == 1 && listed.first?.title == "Standup", "session list reads ScriptaScripts layout")
        try? FileManager.default.removeItem(at: tempRoot)

        if failures == 0 {
            print("{\"status\":\"ok\",\"self_test\":true}")
            return .success
        }
        print("{\"status\":\"failed\",\"failures\":\(failures)}")
        return .transcriptionFailed
    }

    // MARK: - parsing helpers

    struct ParsedFlags {
        var positional: [String] = []
        var formatJSON = false
        var overwrite = false
        var language: String?
        var output: String?
        var model: String?
        var limit: Int?
        var includeAudio = false
        var unknown: [String] = []
    }

    static func parseFlags(_ args: [String]) -> ParsedFlags {
        var opts = ParsedFlags()
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--format":
                i += 1
                if i < args.count, args[i] == "json" {
                    opts.formatJSON = true
                } else {
                    opts.unknown.append("--format")
                }
            case "--format=json":
                opts.formatJSON = true
            case "--overwrite":
                opts.overwrite = true
            case "--language":
                i += 1
                if i < args.count { opts.language = args[i] } else { opts.unknown.append("--language") }
            case "--output":
                i += 1
                if i < args.count { opts.output = args[i] } else { opts.unknown.append("--output") }
            case "--model":
                i += 1
                if i < args.count { opts.model = args[i] } else { opts.unknown.append("--model") }
            case "--limit":
                i += 1
                if i < args.count, let n = Int(args[i]), n >= 0 {
                    opts.limit = n
                } else {
                    opts.unknown.append("--limit")
                }
            case "--include-audio":
                opts.includeAudio = true
            default:
                if a.hasPrefix("--language=") {
                    opts.language = String(a.dropFirst("--language=".count))
                } else if a.hasPrefix("--output=") {
                    opts.output = String(a.dropFirst("--output=".count))
                } else if a.hasPrefix("--model=") {
                    opts.model = String(a.dropFirst("--model=".count))
                } else if a.hasPrefix("--limit="), let n = Int(a.dropFirst("--limit=".count)), n >= 0 {
                    opts.limit = n
                } else if a.hasPrefix("-") {
                    opts.unknown.append(a)
                } else {
                    opts.positional.append(a)
                }
            }
            i += 1
        }
        return opts
    }

    static func printUsage(to stream: UnsafeMutablePointer<FILE>) {
        let text = """
        scripta — Scripta local CLI (whisper.cpp file ASR + Ollama summary)

        Binary product: scripta-cli (APFS-safe; use scripts/scripta wrapper as `scripta`)

        Usage:
          scripta doctor [--format json]
          scripta transcribe <audio> [--language en-US] [--output dir] [--overwrite]
          scripta summarize <transcript.md|json> [--model qwen2.5:3b] [--language en-US] [--output dir] [--overwrite]
          scripta process <audio> [--language en-US] [--model qwen2.5:3b] [--output dir] [--overwrite]
          scripta session list [--limit N]
          scripta session export <id> [--output dir] [--overwrite] [--include-audio]

        Exit codes:
          0 success
          2 invalid arguments
          3 dependency missing (whisper model / Ollama)
          4 transcription / decode failure
          5 Ollama failure
          6 path / permission / overwrite conflict

        """
        fputs(text, stream)
    }

    static func printJSON(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            fputs("failed to encode JSON\n", stderr)
            return
        }
        print(text)
    }

    final class Box<T> {
        var value: T?
        var error: Error?
    }

    static func runAsync<T>(_ body: @escaping () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = Box<T>()
        Task {
            box.value = await body()
            sem.signal()
        }
        sem.wait()
        return box.value!
    }

    static func runAsyncThrowing<T>(_ body: @escaping () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = Box<T>()
        Task {
            do {
                box.value = try await body()
            } catch {
                box.error = error
            }
            sem.signal()
        }
        sem.wait()
        if let error = box.error { throw error }
        return box.value!
    }
}
