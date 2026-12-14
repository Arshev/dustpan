import Foundation

/// Why one item was not removed. Stable and small: the app turns it into a short localized message.
public enum CleanupFailure: Equatable, Sendable {
    /// A running program uses the directory.
    case inUse
    /// The item has unsaved work (or is unknown to git) and its removal was not confirmed.
    case notConfirmed
    /// The target is not the selected worktree's own files (protected path, nested tree, changed link).
    case refused
    /// The rules, re-checked right before acting, no longer allow removing it.
    case notDeletable
    /// The worktree gained unsaved work after the user confirmed what was shown.
    case changedSinceConfirmation
    /// A folder inside the worktree could not be read, so repositories in it could not be ruled out.
    case unreadable
    /// The git executable could not be run.
    case gitNotFound
    /// git exited with an error before the directory moved: its first stderr line, nil when it printed none.
    case gitFailed(String?)
    /// Anything else (the Trash failed before the directory moved), with the system's description.
    case failed(String)
}

public struct CleanupResult: Equatable, Sendable {
    public var id: URL
    /// Set when the item was removed, even partly: `problems` lists what failed after the directory moved.
    public var outcome: RemovalOutcome?
    public var error: CleanupFailure?

    public init(id: URL, outcome: RemovalOutcome? = nil, error: CleanupFailure? = nil) {
        self.id = id
        self.outcome = outcome
        self.error = error
    }
}

public struct CleanupReport: Equatable, Sendable {
    public var results: [CleanupResult]
    public var freeBefore: Int64
    public var freeAfter: Int64
    /// Bytes of the items that went to the Trash; they are freed only when the Trash is emptied.
    public var trashedBytes: Int64

    public var freedBytes: Int64 { max(0, freeAfter - freeBefore) }

    public init(results: [CleanupResult], freeBefore: Int64, freeAfter: Int64, trashedBytes: Int64) {
        self.results = results
        self.freeBefore = freeBefore
        self.freeAfter = freeAfter
        self.trashedBytes = trashedBytes
    }
}

/// Removes the selected items one by one; a failing item does not stop the others.
public struct CleanupExecutor: Sendable {
    private let remover: WorktreeRemover
    private let freeSpaceAt: URL

    public init(remover: WorktreeRemover, freeSpaceAt: URL) {
        self.remover = remover
        self.freeSpaceAt = freeSpaceAt
    }

    /// - Parameter confirmed: ids whose unsaved work the user agreed to move to the Trash.
    /// Items are removed deepest path first, then biggest first; results come in the order of `items`.
    /// The remover re-reads the facts itself, so an item that gained unsaved work since the scan is refused
    /// unless confirmed. A confirmation covers only the unsaved work in the item's own facts, which is what the
    /// user was shown.
    public func clean(_ items: [WorktreeItem], confirmed: Set<URL>) async -> CleanupReport {
        let before = try? FreeSpace.available(at: freeSpaceAt)
        var byIndex: [Int: CleanupResult] = [:]
        // Deepest first, so a tree inside another selected tree goes before its parent; then the biggest.
        let order = items.indices.sorted {
            let (a, b) = (items[$0], items[$1])
            let (da, db) = (a.id.pathComponents.count, b.id.pathComponents.count)
            return da != db ? da > db : a.size > b.size
        }
        for index in order {
            let item = items[index]
            do {
                let outcome = try await remove(item, confirmed: confirmed.contains(item.id))
                byIndex[index] = CleanupResult(id: item.id, outcome: outcome)
            } catch {
                byIndex[index] = CleanupResult(id: item.id, error: Self.failure(error))
            }
        }
        // Reported in the order given.
        let results = items.indices.compactMap { byIndex[$0] }
        let after = try? FreeSpace.available(at: freeSpaceAt)
        // An unmeasured side counts as unchanged: better "0 freed" than a made-up number.
        let freeBefore = before ?? after ?? 0
        let trashed = Set(results.filter { $0.outcome?.trashedTo != nil }.map(\.id))
        return CleanupReport(
            results: results, freeBefore: freeBefore, freeAfter: after ?? freeBefore,
            trashedBytes: items.filter { trashed.contains($0.id) }.reduce(0) { $0 + $1.size })
    }

    private func remove(_ item: WorktreeItem, confirmed: Bool) async throws -> RemovalOutcome {
        switch item.kind {
        case .registered(let facts, let baseRef, let localBaseBranch):
            try await remover.remove(
                facts.entry, commonGitDir: facts.commonGitDir, baseRef: baseRef, localBaseBranch: localBaseBranch,
                pr: item.pr, confirmed: confirmed, shownUnsaved: confirmed ? UnsavedSnapshot(facts) : nil)
        case .unknownToGit:
            try await remover.removeUnknownToGit(item.id, confirmed: confirmed)
        }
    }

    private static func failure(_ error: Error) -> CleanupFailure {
        switch error {
        case RemovalError.notDeletable(let badges): badges.contains(.inUse) ? .inUse : .notDeletable
        case RemovalError.confirmationRequired: .notConfirmed
        case RemovalError.outsideObject: .refused
        case RemovalError.changedSinceConfirmation: .changedSinceConfirmation
        case FactsError.unreadableDirectory: .unreadable
        case ProcessError.toolNotFound: .gitNotFound
        case ProcessError.nonZeroExit(_, let stderr):
            .gitFailed(stderr.split(whereSeparator: \.isNewline).first.map(String.init))
        case ProcessError.emptyArgument: .gitFailed(nil)
        default: .failed(error.localizedDescription)
        }
    }
}
