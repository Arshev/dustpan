import Foundation

public protocol SnapshotListing: Sendable {
    /// Local Time Machine snapshot names, or nil when they could not be read.
    func timeMachineSnapshots() async -> [String]?
}

public struct TmutilSnapshots: SnapshotListing {
    private let runner: any CommandRunning
    private let tmutil: URL
    private let timeout: Duration

    public init(runner: any CommandRunning, tmutil: URL, timeout: Duration = .seconds(10)) {
        self.runner = runner
        self.tmutil = tmutil
        self.timeout = timeout
    }

    /// Any failure or timeout gives nil: the caller shows no snapshot line then.
    public func timeMachineSnapshots() async -> [String]? {
        let (runner, tmutil) = (runner, tmutil)
        guard
            let result = try? await withTimeout(timeout, {
                try await runner.run(tmutil, ["listlocalsnapshots", "/"])
            }),
            result.status == 0
        else { return nil }
        return parseLocalSnapshots(result.stdoutString)
    }
}

/// Names of `com.apple.TimeMachine.*.local` lines; lines mentioning `dataless` (any case) do not count.
public func parseLocalSnapshots(_ output: String) -> [String] {
    output.split(whereSeparator: \.isNewline).compactMap { line in
        let name = line.trimmingCharacters(in: .whitespaces)
        guard name.hasPrefix("com.apple.TimeMachine."), name.hasSuffix(".local"),
            !name.localizedCaseInsensitiveContains("dataless")
        else { return nil }
        return name
    }
}

/// True when a cleanup was expected to free at least 1 MiB at once, freed less than half of that, and local
/// snapshots exist that may still hold the blocks.
public func snapshotsMayHoldSpace(freed: Int64, expected: Int64, snapshots: [String]?) -> Bool {
    guard let snapshots, !snapshots.isEmpty else { return false }
    return expected >= 1_048_576 && freed * 2 < expected
}

public let deleteSnapshotsCommand = "tmutil deletelocalsnapshots /"
