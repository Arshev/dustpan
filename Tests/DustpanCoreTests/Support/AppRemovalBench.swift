import Foundation

@testable import DustpanCore

/// Records `recycle` calls and moves the bundle into its own temp "trash", so a recycled bundle is really gone; with
/// `moves: false` it answers like Finder after a cancelled prompt: no error, a place, and the bundle left where it was.
/// Never calls NSWorkspace and never touches the real Trash.
final class FakeRecycler: AppRecycling, @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var recorded: [URL] = []
    private let failure: Error?
    private let moves: Bool
    /// Runs inside `recycle`, after the call is recorded and before the bundle moves.
    var onRecycle: (@Sendable (URL) -> Void)?

    init(failure: Error? = nil, moves: Bool = true) throws {
        self.failure = failure
        self.moves = moves
        let base = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-test-app-trash-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        folder = base
    }

    var calls: [URL] { lock.withLock { recorded } }

    func recycle(_ app: URL) async throws -> URL? {
        lock.withLock { recorded.append(app) }
        onRecycle?(app)
        if let failure { throw failure }
        let target = folder.appending(path: app.lastPathComponent, directoryHint: .isDirectory)
        if moves { try FileManager.default.moveItem(at: app, to: target) }
        return target
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

struct FakeRunningApps: RunningAppsListing {
    var apps: [RunningApp] = []
    func running() async -> [RunningApp] { apps }
}

struct FakeAppUsage: UsageSnapshotting {
    var value = UsageSnapshot(paths: [])
    func snapshot() async -> UsageSnapshot { value }
}

struct RecycleBoom: Error, LocalizedError {
    var errorDescription: String? { "user cancelled" }
}
