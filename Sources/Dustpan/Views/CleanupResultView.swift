import DustpanCore
import SwiftUI

/// What the last cleanup really did, across both sections: space freed on the disk, what waits in the Trash
/// (worktrees and dumps), branches and commits kept, and every failure by item.
struct CleanupResultView: View {
    let summary: CleanupSummary
    /// Items as they were when cleaned, to name them after the rescan dropped them.
    let items: [URL: WorktreeItem]
    /// Paths inside it are shown as `~/…`.
    var home: URL = .homeDirectory
    @State private var shownFreed: Int64 = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let counterSteps = 14

    enum Headline { case allRemoved, someFailed, nothingRemoved }

    /// Both sections together. Partly removed worktrees (problems after the move) count as failures, not as success;
    /// a database counts as removed only without an error (its dump may be in the Trash while the `DROP` failed).
    static func headline(of summary: CleanupSummary) -> Headline {
        let worktrees = summary.worktrees?.results ?? []
        let databases = summary.databases?.results ?? []
        let dropped = databases.filter { $0.error == nil }.count
        let removed = worktrees.filter { $0.outcome != nil }.count + dropped
        let total = worktrees.count + databases.count
        if removed == 0 && total > 0 { return .nothingRemoved }
        let clean = worktrees.filter { $0.outcome?.problems.isEmpty == true }.count + dropped
        return clean == total ? .allRemoved : .someFailed
    }

    private var headline: Headline { Self.headline(of: summary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if summary.trashedBytes > 0 {
                line("trash", Text("\(formattedBytes(summary.trashedBytes)) in Trash — space returns after you empty it", bundle: .module))
            }
            // In the order they were cleaned: databases first.
            ForEach(summary.databases?.results ?? [], id: \.id) { result in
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

    private func line(_ symbol: String, _ text: Text, tint: Color? = nil) -> some View {
        Label {
            text.foregroundStyle(.secondary).textSelection(.enabled)
        } icon: {
            Image(systemName: symbol)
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
