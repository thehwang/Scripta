import Foundation

/// Stable process exit codes for the `scripta` CLI.
public enum CLIExitCode: Int32, Sendable {
    case success = 0
    case invalidArguments = 2
    case dependencyMissing = 3
    case transcriptionFailed = 4
    case ollamaFailed = 5
    case pathOrPermission = 6
}
