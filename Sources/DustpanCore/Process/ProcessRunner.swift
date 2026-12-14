import Foundation

public struct ProcessResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
}

public enum ProcessError: Error, Equatable {
    case emptyArgument(index: Int)
    case toolNotFound(String)
    case nonZeroExit(status: Int32, stderr: String)
}

public protocol CommandRunning: Sendable {
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String]) async throws -> ProcessResult
    /// Like `run`, without the inherited variables named in `unsetting` (`env` may set them again).
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult
}

extension CommandRunning {
    /// A runner that does not implement it ignores `unsetting` (test doubles); `ProcessRunner` implements it.
    public func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        try await run(tool, args, cwd: cwd, env: env)
    }

    public func run(_ tool: URL, _ args: [String], cwd: URL? = nil) async throws -> ProcessResult {
        try await run(tool, args, cwd: cwd, env: [:])
    }
}

/// Runs external programs directly (no shell) with an argument array.
public struct ProcessRunner: CommandRunning {
    public init() {}

    public func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String]
    ) async throws -> ProcessResult {
        try await run(tool, args, cwd: cwd, env: env, unsetting: [])
    }

    public func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        if let index = args.firstIndex(where: \.isEmpty) {
            throw ProcessError.emptyArgument(index: index)
        }

        guard FileManager.default.isExecutableFile(atPath: tool.path(percentEncoded: false)) else {
            throw ProcessError.toolNotFound(tool.path(percentEncoded: false))
        }

        let process = Process()
        process.executableURL = tool
        process.arguments = args
        process.currentDirectoryURL = cwd
        process.environment = ProcessInfo.processInfo.environment.filter { !unsetting.contains($0.key) }
            .merging(env) { _, new in new }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        // Drain both pipes concurrently so large output cannot block the child.
        async let stdout = Self.drain(outPipe.fileHandleForReading)
        async let stderr = Self.drain(errPipe.fileHandleForReading)

        let status: Int32
        do {
            status = try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    // Close write ends so the drain tasks reach EOF.
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            _ = await (stdout, stderr)
            throw error
        }
        return ProcessResult(status: status, stdout: await stdout, stderr: await stderr)
    }

    private static func drain(_ handle: FileHandle) async -> Data {
        // Blocking reads run on a GCD queue so they never occupy cooperative-pool threads.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: (try? handle.readToEnd()) ?? Data())
            }
        }
    }
}
