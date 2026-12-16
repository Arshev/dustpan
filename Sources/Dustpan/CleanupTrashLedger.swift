import DustpanCore
import Foundation

/// What one cleanup left in the Trash and what it should have freed at once, read from the sections' reports and
/// the items as they were when cleaned (rulings 6 and 9).
struct CleanupTrashLedger {
    /// Objects that went to the Trash and could be recorded there: only these may later be removed from it.
    private(set) var records: [TrashRecord] = []
    /// Objects that went to the Trash without a known place there, or whose place could not be recorded.
    private(set) var untracked = 0
    /// Emptied logs, deleted simulators and dropped databases. The Trash is not in it.
    private(set) var expectedImmediateBytes: Int64 = 0

    private let trash: any TrashLocating

    /// Sizes come from the scan: the cleaned worktrees and file items, the chosen applications and their leftovers,
    /// the databases sent to the cleanup. Dumps are never recorded: they are the only way back to a dropped database.
    init(
        trash: any TrashLocating, databases: [DatabaseItem], databaseResult: DatabaseCleanupReport?,
        files: [FileItem], fileResult: FileCleanupReport?, apps: [AppItem], leftovers: [URL: [AppLeftover]],
        appResult: AppCleanupReport?, worktrees: [WorktreeItem], worktreeResult: CleanupReport?
    ) {
        self.trash = trash
        let databaseSizes = Dictionary(databases.map { ($0.id, $0.size) }, uniquingKeysWith: { first, _ in first })
        for result in databaseResult?.results ?? [] where result.outcome != nil && result.error == nil {
            expectedImmediateBytes += databaseSizes[result.id] ?? 0
        }
        let fileItems = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for result in fileResult?.results ?? [] {
            guard let outcome = result.outcome, !result.skippedAsNested else { continue }
            let item = fileItems[result.id]
            expectedImmediateBytes += outcome.freedByTruncate
            if case .simctlDelete = item?.action { expectedImmediateBytes += item?.size ?? 0 }
            // Ruling 6 records only the `.trash` action; anything else that names a Trash place is only counted.
            if item?.action == .trash {
                trashed(outcome.trashedTo, bytes: item?.size ?? 0, title: result.title)
            } else if outcome.trashedTo != nil {
                untracked += 1
            }
        }
        let appItems = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for result in appResult?.results ?? [] where result.error == nil {
            trashed(result.trashedTo, bytes: appItems[result.id]?.bundleSize ?? 0, title: result.name)
            let chosen = Dictionary(
                (leftovers[result.id] ?? []).map { ($0.id, $0.item.size) }, uniquingKeysWith: { first, _ in first })
            for leftover in result.leftovers {
                guard let outcome = leftover.outcome, !leftover.skippedAsNested else { continue }
                trashed(outcome.trashedTo, bytes: chosen[leftover.id] ?? 0, title: leftover.title)
            }
        }
        let trees = Dictionary(worktrees.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for result in worktreeResult?.results ?? [] {
            guard let outcome = result.outcome else { continue }
            let item = trees[result.id]
            let wentToTrash = item.map { $0.verdict.action == .trashAndPrune || $0.verdict.action == .trashOnly }
            guard outcome.trashedTo != nil || wentToTrash == true else { continue }
            trashed(outcome.trashedTo, bytes: item?.size ?? 0, title: item?.title ?? result.id.lastPathComponent)
        }
    }

    private mutating func trashed(_ place: URL?, bytes: Int64, title: String) {
        if let place, let record = TrashRecorder.capture(place, bytes: bytes, title: title, trash: trash) {
            records.append(record)
        } else {
            untracked += 1
        }
    }
}
