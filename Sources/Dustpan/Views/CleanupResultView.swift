import DustpanCore
import SwiftUI

/// What the last cleanup really did, across all sections: space freed on the disk, what waits in the Trash
/// (worktrees, files, applications and dumps), how many items went where, branches and commits kept, and every failure by item.
struct CleanupResultView: View {
    let summary: CleanupSummary
    /// Items as they were when cleaned, to name them after the rescan dropped them.
    let items: [URL: WorktreeItem]
    /// File items as they were when cleaned, to count them by action.
    var files: [URL: FileItem] = [:]
    /// Paths inside it are shown as `~/…`.
    var home: URL = .homeDirectory
    /// What dustpan's own objects in the Trash weigh; a button offers their removal when it is above 0.
    var purgeableBytes: Int64 = 0
    var askToPurge: (() -> Void)?
    @State private var shownFreed: Int64 = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let counterSteps = 14

    enum Headline { case allRemoved, someFailed, nothingRemoved }

    /// All sections together. Partly removed worktrees (problems after the move) count as failures, not as success;
    /// a database counts as removed only without an error (its dump may be in the Trash while the `DROP` failed); a
    /// file item or leftover that went with a selected folder around it is not counted at all. An application counts
    /// once; the leftovers of a removed one count as file items, those of one that stayed were only kept.
    static func headline(of summary: CleanupSummary) -> Headline {
        let worktrees = summary.worktrees?.results ?? []
        let databases = summary.databases?.results ?? []
        let apps = summary.apps?.results ?? []
        let leftovers = apps.filter { $0.error == nil }.flatMap(\.leftovers)
        let files = ((summary.files?.results ?? []) + leftovers).filter { !$0.skippedAsNested }
        let dropped = databases.filter { $0.error == nil }.count
        let cleanedFiles = files.filter { $0.outcome != nil }.count
        let removedApps = apps.filter { $0.error == nil }.count
        let removed = worktrees.filter { $0.outcome != nil }.count + dropped + cleanedFiles + removedApps
        let total = worktrees.count + databases.count + files.count + apps.count
        if removed == 0 && total > 0 { return .nothingRemoved }
        let clean =
            worktrees.filter { $0.outcome?.problems.isEmpty == true }.count + dropped + cleanedFiles + removedApps
        return clean == total ? .allRemoved : .someFailed
    }

    struct FileCounts: Equatable {
        var trashed = 0, emptied = 0, simulators = 0
    }

    /// Cleaned file items by what happened to them. The item's action decides; without the item, a truncation and a
    /// known place in the Trash still tell.
    static func fileCounts(_ results: [FileCleanupResult], items: [URL: FileItem]) -> FileCounts {
        var counts = FileCounts()
        for result in results {
            guard let outcome = result.outcome else { continue }
            switch items[result.id]?.action {
            case .trash: counts.trashed += 1
            case .truncate: counts.emptied += 1
            case .simctlDelete: counts.simulators += 1
            case .none?: break
            case nil:
                if outcome.freedByTruncate > 0 {
                    counts.emptied += 1
                } else if outcome.trashedTo != nil {
                    counts.trashed += 1
                }
            }
        }
        return counts
    }

    private var headline: Headline { Self.headline(of: summary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if summary.stillInTrashBytes > 0 {
                line("trash", Text("\(formattedBytes(summary.stillInTrashBytes)) in Trash — space returns after you empty it", bundle: .module))
            }
            trashPurgeLines
            snapshotLines
            fileCountLines
            // In the order they were cleaned: databases, files, applications, worktrees.
            ForEach(summary.databases?.results ?? [], id: \.id) { result in
                details(result)
            }
            ForEach(Array((summary.files?.results ?? []).enumerated()), id: \.offset) { _, result in
                details(result)
            }
            ForEach(Array((summary.apps?.results ?? []).enumerated()), id: \.offset) { _, result in
                details(result)
            }
            ForEach(summary.worktrees?.results ?? [], id: \.id) { result in
                details(result)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .task(id: summary) { await countUp() }
    }

    @ViewBuilder private var header: some View {
        switch headline {
        case .nothingRemoved:
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Nothing was removed", bundle: .module)
                    .font(.title3.weight(.semibold))
            }
        case .allRemoved, .someFailed:
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Group {
                    if headline == .allRemoved {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                    } else {
                        Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
                    }
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Freed \(formattedBytes(shownFreed))", bundle: .module)
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(shownFreed)))
                    Text("change in free space on the disk", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The offer to remove dustpan's own objects from the Trash, what a removal did, what could not be offered.
    @ViewBuilder private var trashPurgeLines: some View {
        if purgeableBytes > 0, let askToPurge {
            Button(action: askToPurge) {
                Text("Remove these from the Trash (\(formattedBytes(purgeableBytes)))", bundle: .module)
            }
            .buttonStyle(.bordered)
            .padding(.leading, 28)
        }
        if let purge = summary.purge {
            let results = purge.results
            if purge.purgedBytes > 0 {
                line("trash.slash", Text("Removed from the Trash: \(formattedBytes(purge.purgedBytes))", bundle: .module))
            }
            let noLonger = results.count { $0.error == .gone || $0.error == .notInTrash }
            if noLonger > 0 {
                line("questionmark.folder", Text("\(noLonger) items were no longer in the Trash", bundle: .module))
            }
            let failed = results.count {
                switch $0.error {
                case .changed, .removeFailed: true
                default: false
                }
            }
            if failed > 0 {
                line(
                    "exclamationmark.triangle",
                    Text("\(failed) items could not be removed from the Trash", bundle: .module), tint: .orange)
            }
        }
        if summary.untrackedTrashCount > 0 {
            line(
                "questionmark.folder",
                Text("\(summary.untrackedTrashCount) items could not be found in the Trash; empty it in Finder to free their space", bundle: .module))
        }
        // Only beside the offer: it says why the dumps are not in it. Without an offer, the dump's own line says enough.
        if summary.dumpsInTrash > 0, purgeableBytes > 0 || summary.purge != nil {
            line(
                "arrow.down.doc",
                Text("Database dumps stay in the Trash: they are the way back to the deleted databases", bundle: .module))
        }
    }

    /// Why little came back though much was expected, and the command that frees it at once.
    @ViewBuilder private var snapshotLines: some View {
        if summary.snapshotsHoldSpace {
            line(
                "clock.arrow.circlepath",
                Text("A local Time Machine snapshot still holds this space. It comes back when macOS deletes the snapshot; to free it now, run:", bundle: .module))
            Text(verbatim: deleteSnapshotsCommand)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(.leading, 28)
        }
    }

    @ViewBuilder private func details(_ result: CleanupResult) -> some View {
        let title = items[result.id]?.title ?? result.id.lastPathComponent
        if let error = result.error {
            line(
                "exclamationmark.triangle", Text("Could not remove \(title): \(reason(error))", bundle: .module),
                tint: .orange)
        }
        if let outcome = result.outcome {
            if let branch = outcome.branchKept {
                line("arrow.triangle.branch", Text("Branch kept: \(branch)", bundle: .module))
            }
            if let ref = outcome.keptRef {
                line("bookmark", Text("Commits kept in \(ref)", bundle: .module))
            }
            if !outcome.nestedRepos.isEmpty {
                line(
                    "shippingbox",
                    Text("Other repositories inside \(title) went to the Trash with it", bundle: .module))
            }
            ForEach(Array(outcome.problems.enumerated()), id: \.offset) { _, problem in
                line(
                    "exclamationmark.triangle", Text("Problem after removing \(title): \(problem)", bundle: .module),
                    tint: .orange)
            }
        }
    }

    @ViewBuilder private var fileCountLines: some View {
        let apps = summary.apps?.results ?? []
        let removedApps = apps.filter { $0.error == nil }
        if !removedApps.isEmpty {
            line("square.grid.2x2", Text("\(removedApps.count) apps moved to the Trash", bundle: .module), slot: "trash")
        }
        let counts = Self.fileCounts(summary.files?.results ?? [], items: files)
        // Leftovers only ever go to the Trash: they count with the file items there.
        let trashed = counts.trashed + removedApps.flatMap(\.leftovers).count { $0.outcome != nil }
        if trashed > 0 {
            line("trash", Text("\(trashed) items moved to the Trash", bundle: .module))
        }
        if counts.emptied > 0 {
            line("scissors", Text("\(counts.emptied) logs emptied", bundle: .module), slot: "trash")
        }
        if counts.simulators > 0 {
            line("ipad.and.iphone", Text("\(counts.simulators) simulators deleted", bundle: .module), slot: "trash")
        }
    }

    /// Why an application was not removed, and that its files were kept with it; why a leftover was not removed.
    @ViewBuilder private func details(_ result: AppCleanupResult) -> some View {
        if let error = result.error {
            line(
                "exclamationmark.triangle", Text("Could not remove \(result.name): \(reason(error))", bundle: .module),
                tint: .orange)
            if !result.leftovers.isEmpty {
                line("doc.on.doc", Text("\(result.name) was not removed — its files were kept", bundle: .module))
            }
        } else {
            ForEach(Array(result.leftovers.enumerated()), id: \.offset) { _, leftover in
                details(leftover)
            }
        }
    }

    /// Why a file item was not cleaned.
    @ViewBuilder private func details(_ result: FileCleanupResult) -> some View {
        if let error = result.error {
            line(
                "exclamationmark.triangle", Text("Could not remove \(result.title): \(reason(error))", bundle: .module),
                tint: .orange)
        }
    }

    /// A dump in the Trash (also when the `DROP` then failed: both are said), and why a database was not dropped.
    @ViewBuilder private func details(_ result: DatabaseCleanupResult) -> some View {
        if let outcome = result.outcome, outcome.wasDumped {
            // The Trash may not say where it put the dump: the line stays, without a place.
            let dumped = line("arrow.down.doc", Text("Dump of \(result.name) is in the Trash", bundle: .module))
            if let place = outcome.dumpTrashedTo {
                dumped.help(Text(verbatim: place.path(percentEncoded: false)))
            } else {
                dumped
            }
        }
        if let error = result.error {
            line(
                "exclamationmark.triangle",
                Text("Could not delete database \(result.name): \(reason(error))", bundle: .module), tint: .orange)
        }
    }

    /// - Parameter slot: a symbol whose width the icon takes, centered in it, so a wide symbol does not push its
    ///   text off the line of the others.
    private func line(_ symbol: String, _ text: Text, tint: Color? = nil, slot: String? = nil) -> some View {
        Label {
            text.foregroundStyle(.secondary).textSelection(.enabled)
        } icon: {
            Group {
                if let slot {
                    Image(systemName: slot).hidden().overlay { Image(systemName: symbol) }
                } else {
                    Image(systemName: symbol)
                }
            }
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
        }
    }

    private func reason(_ failure: CleanupFailure) -> String {
        switch failure {
        case .inUse: String(localized: "a running program is using the folder", bundle: .module)
        case .notConfirmed: String(localized: "unsaved work was not confirmed", bundle: .module)
        case .refused: String(localized: "refused: not the selected worktree's own files", bundle: .module)
        case .notDeletable: String(localized: "it can no longer be removed", bundle: .module)
        case .changedSinceConfirmation: String(localized: "changed since you confirmed — scan again", bundle: .module)
        case .unreadable: String(localized: "a folder inside could not be read", bundle: .module)
        case .gitNotFound: String(localized: "git not found", bundle: .module)
        case .gitFailed(let detail?): detail
        case .gitFailed(nil): String(localized: "git reported an error", bundle: .module)
        case .failed(let detail): detail
        }
    }

    /// A `Text`, not a `String`: it follows the window's language like the line around it.
    private func reason(_ failure: DatabaseFailure) -> Text {
        switch failure {
        case .inUse: Text("someone is connected to it", bundle: .module)
        case .gone: Text("it no longer exists", bundle: .module)
        case .changedSinceConfirmation: Text("changed since you confirmed — scan again", bundle: .module)
        case .notAllowed: Text("it is a project or system database", bundle: .module)
        case .noPermission: Text("no permission to delete it", bundle: .module)
        case .needsPassword: Text("the server requires a password", bundle: .module)
        case .ownersNotVerified(let gaps):
            // Ruling R17: what the cleanup's own fresh read could not reach.
            joined(LinksGap.all(gaps, home: home).map(reason))
        case .psqlMissing: Text("psql not found", bundle: .module)
        case .dumpToolMissing(let major): Text("pg_dump \(major) or newer not found", bundle: .module)
        case .notEnoughSpaceForDump: Text("not enough free space for the dump", bundle: .module)
        case .sizeUnknown:
            Text("its size is unknown (no access to it), so the space for the dump cannot be checked", bundle: .module)
        case .dumpFailed(let detail?) where !detail.isEmpty: Text("the dump failed: \(detail)", bundle: .module)
        case .dumpFailed: Text("the dump failed", bundle: .module)
        case .dumpNotTrashed(let path):
            Text("the dump could not be moved to the Trash; it is at \(path)", bundle: .module)
        case .failed(let detail?) where !detail.isEmpty: Text(verbatim: detail)
        case .failed: Text("Postgres reported an error", bundle: .module)
        }
    }

    /// The system's own words (a Trash or simctl message) follow the localized lead.
    private func reason(_ failure: FileFailure) -> Text {
        switch failure {
        // Also when the in-use check itself failed: then nothing can be proved free.
        case .inUse: Text("it may be in use by a running program", bundle: .module)
        case .gone: Text("it is no longer there", bundle: .module)
        case .changed: Text("it changed since the scan — scan again", bundle: .module)
        case .outsideRoot: Text("it is outside the folder it was found in", bundle: .module)
        case .notAllowed: Text("it may not be removed", bundle: .module)
        case .trashFailed(let detail) where !detail.isEmpty:
            Text("could not move it to the Trash: \(detail)", bundle: .module)
        case .trashFailed: Text("could not move it to the Trash", bundle: .module)
        case .truncateFailed(let detail) where !detail.isEmpty:
            Text("could not empty the log: \(detail)", bundle: .module)
        case .truncateFailed: Text("could not empty the log", bundle: .module)
        case .hasOtherLinks:
            Text("the log has another name (a hard link) that would be emptied too", bundle: .module)
        case .simulatorFailed(let detail?) where !detail.isEmpty:
            Text("simctl could not delete it: \(detail)", bundle: .module)
        case .simulatorFailed: Text("simctl could not delete it", bundle: .module)
        case .simulatorNotFreed: Text("simctl finished, but its data is still on the disk", bundle: .module)
        }
    }

    private func reason(_ failure: AppFailure) -> Text {
        switch failure {
        case .running: Text("running", bundle: .module)
        case .inUse: Text("in use", bundle: .module)
        case .gone: Text("gone", bundle: .module)
        case .changed: Text("changed since the scan", bundle: .module)
        case .outsideRoot: Text("outside its folder", bundle: .module)
        case .notAllowed: Text("not allowed", bundle: .module)
        // Finder's own words: a cancelled password prompt, a locked file.
        case .recycleFailed(let detail): Text("Finder: \(detail)", bundle: .module)
        case .notMoved: Text("Finder did not move it", bundle: .module)
        }
    }

    /// "a; b". An empty list (the executor never refuses without a cause) still says what happened.
    private func joined(_ reasons: [Text]) -> Text {
        guard let first = reasons.first else { return Text("links could not be checked", bundle: .module) }
        return reasons.dropFirst().reduce(first) { $0 + Text(verbatim: "; ") + $1 }
    }

    private func reason(_ gap: LinksGap) -> Text {
        switch gap {
        case .gitMissing: Text("links not checked: git not found", bundle: .module)
        case .repositories(let paths): Text("links not checked: git could not read \(paths)", bundle: .module)
        case .folders(let paths): Text("links not checked: can't read \(paths)", bundle: .module)
        }
    }

    /// Counts up to the freed amount; with Reduce Motion the final figure appears at once.
    private func countUp() async {
        let target = summary.freedBytes
        guard !reduceMotion, target > 0 else {
            shownFreed = target
            return
        }
        shownFreed = 0
        for step in 1...Self.counterSteps {
            try? await Task.sleep(for: .milliseconds(55))
            if Task.isCancelled { return }
            withAnimation(.smooth(duration: 0.2)) {
                shownFreed = target * Int64(step) / Int64(Self.counterSteps)
            }
        }
    }
}
