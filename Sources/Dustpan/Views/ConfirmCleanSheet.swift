import DustpanCore
import SwiftUI

/// Shows what would go to the Trash with each worktree that has unsaved work, or a folder git does not know, every
/// selected database and simulator, which are deleted for good, and the logs emptied in place. "Cancel" removes
/// nothing at all.
struct ConfirmCleanSheet: View {
    let items: [WorktreeItem]
    var databases: [DatabaseItem] = []
    /// The whole file selection: the sheet lists its simulators and its logs; the rest goes to the Trash.
    var files: [FileItem] = []
    let confirm: () -> Void
    let cancel: () -> Void

    private static let shownLimit = 20

    private enum Reason { case unsaved, nestedRepos, unknownToGit, keptCommits }

    /// Why an item asks for confirmation; unsaved work outweighs other repositories inside, which outweigh a
    /// detached commit to keep.
    private static func reason(_ item: WorktreeItem) -> Reason {
        guard case .registered(let facts, _, _) = item.kind else { return .unknownToGit }
        if !facts.dirtyFiles.isEmpty || !facts.unpushedCommits.isEmpty { return .unsaved }
        return facts.nestedRepos.isEmpty ? .keptCommits : .nestedRepos
    }

    private var simulators: [FileItem] {
        files.filter { if case .simctlDelete = $0.action { true } else { false } }
    }

    private var logs: [FileItem] { files.filter { $0.action == .truncate } }

    private var logsToEmpty: Int { logs.count }

    /// The title follows what the sheet lists; a mix, and anything with databases, simulators or logs, gets a
    /// neutral one (those have their own lines).
    private var title: Text {
        let reasons = Set(items.map(Self.reason))
        guard databases.isEmpty, simulators.isEmpty, logsToEmpty == 0 else {
            return Text("Check before deleting", bundle: .module)
        }
        guard reasons.count == 1, let only = reasons.first else {
            return Text("Check before deleting", bundle: .module)
        }
        switch only {
        case .unsaved: return Text("These worktrees have unsaved work", bundle: .module)
        case .nestedRepos: return Text("Other repositories are inside these worktrees", bundle: .module)
        case .unknownToGit: return Text("git does not know these folders", bundle: .module)
        case .keptCommits: return Text("The commits of these worktrees will be kept", bundle: .module)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    title
                        .font(.title3.weight(.semibold))
                }
                // Outside the scrolling list: long worktree details must not push these below the fold.
                if !databases.isEmpty {
                    warning(Text("\(databases.count) databases will be deleted permanently", bundle: .module))
                }
                if !simulators.isEmpty {
                    warning(Text("\(simulators.count) simulators will be deleted permanently", bundle: .module))
                }
                if logsToEmpty > 0 {
                    Label {
                        Text("\(logsToEmpty) logs will be emptied", bundle: .module)
                    } icon: {
                        // In the warnings' slot, so the text lines up with theirs.
                        Image(systemName: "exclamationmark.triangle")
                            .hidden()
                            .overlay { Image(systemName: "scissors").foregroundStyle(.secondary) }
                            .accessibilityHidden(true)
                    }
                    .font(.callout)
                }
            }
            .padding([.horizontal, .top], 22)
            .padding(.bottom, 14)

            Divider()

            if !items.isEmpty || !databases.isEmpty || !simulators.isEmpty || !logs.isEmpty {
                details
                Divider()
            }

            HStack(spacing: 10) {
                Spacer()
                Button(role: .cancel, action: cancel) {
                    Text("Cancel", bundle: .module).frame(minWidth: 70)
                }
                .keyboardShortcut(.cancelAction)
                Button(role: .destructive, action: confirm) {
                    // Databases and simulators do not go to the Trash, and logs are emptied in place.
                    Group {
                        if databases.isEmpty && simulators.isEmpty && logsToEmpty == 0 {
                            Text("Delete to Trash", bundle: .module)
                        } else {
                            Text("Delete", bundle: .module)
                        }
                    }
                    .frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .controlSize(.large)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
        .frame(width: 500)
    }

    /// What exactly goes, scrolling when long.
    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(items) { ItemDetails(item: $0, limit: Self.shownLimit) }
                if !databases.isEmpty {
                    DatabaseDetails(databases: databases)
                }
                if !simulators.isEmpty {
                    SimulatorDetails(simulators: simulators)
                }
                if !logs.isEmpty {
                    LogDetails(logs: logs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: Text) -> some View {
        Label {
            text
        } icon: {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
        .font(.callout)
    }
}

private struct ItemDetails: View {
    let item: WorktreeItem
    let limit: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: item.title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(Text(verbatim: item.id.path(percentEncoded: false)))
            switch item.kind {
            case .unknownToGit:
                note("questionmark.folder", Text("git does not know this folder; it will be moved to the Trash", bundle: .module))
            case .registered(let facts, _, _):
                if !facts.dirtyFiles.isEmpty {
                    section(Text("Changed files", bundle: .module), lines: facts.dirtyFiles)
                }
                if !facts.unpushedCommits.isEmpty {
                    section(
                        Text("Commits not on the server", bundle: .module),
                        lines: facts.unpushedCommits.map { "\($0.sha.prefix(7)) \($0.subject)" })
                    if facts.entry.branch != nil {
                        note(
                            "arrow.triangle.branch",
                            Text("The branch and these commits stay in the repository", bundle: .module))
                    }
                }
                if !facts.nestedRepos.isEmpty {
                    section(
                        Text("Other repositories inside — moved to the Trash with it", bundle: .module),
                        lines: facts.nestedRepos.map(relativeToItem))
                }
                if facts.entry.isDetached && !facts.detachedCommitReachable {
                    note("bookmark", Text("Its commits will be kept in a git reference", bundle: .module))
                }
            }
        }
    }

    /// `path` relative to the worktree folder; the full path when it is not inside.
    private func relativeToItem(_ path: String) -> String {
        let root = item.id.path(percentEncoded: false)
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    private func section(_ heading: Text, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            heading
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
            ForEach(Array(lines.prefix(limit).enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if lines.count > limit {
                Text("and \(lines.count - limit) more", bundle: .module)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 2)
    }

    private func note(_ symbol: String, _ text: Text) -> some View {
        Label { text } icon: { Image(systemName: symbol).accessibilityHidden(true) }
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

/// The selected databases: name, server, size and whether a dump goes to the Trash first; then the total.
private struct DatabaseDetails: View {
    let databases: [DatabaseItem]

    private var total: Int64 { databases.reduce(0) { $0 + $1.size } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Databases are deleted permanently", bundle: .module)
                    .font(.headline)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(databases) { database in
                    row(database)
                }
            }
            .padding(.leading, 2)
            Divider()
            HStack {
                Spacer()
                Text("Total \(formattedBytes(total))", bundle: .module)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
        }
    }

    private func row(_ database: DatabaseItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: database.name)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(verbatim: serverLabel(database))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if database.verdict.badges.contains(.dumpFirst) {
                BadgeCapsule(symbol: "arrow.down.doc", tone: .neutral) { Text("dump to Trash", bundle: .module) }
            }
            Group {
                if database.row.size == nil {
                    Text(verbatim: "—").foregroundStyle(.tertiary)
                } else {
                    Text(verbatim: formattedBytes(database.size)).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .monospacedDigit()
            .frame(minWidth: 56, alignment: .trailing)
        }
    }
}

/// The selected simulators, deleted with `simctl`: name and size; then the total.
private struct SimulatorDetails: View {
    let simulators: [FileItem]

    private var total: Int64 { simulators.reduce(0) { $0 + $1.size } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Simulators are deleted permanently", bundle: .module)
                    .font(.headline)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(simulators) { simulator in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: simulator.title)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: simulator.id.path(percentEncoded: false)))
                        Spacer(minLength: 8)
                        Text(verbatim: formattedBytes(simulator.size))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                }
            }
            .padding(.leading, 2)
            Divider()
            HStack {
                Spacer()
                Text("Total \(formattedBytes(total))", bundle: .module)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
        }
    }
}

/// The selected logs, emptied in place (the files stay): title and size; then the total.
private struct LogDetails: View {
    let logs: [FileItem]

    private var total: Int64 { logs.reduce(0) { $0 + $1.size } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "scissors")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Logs are emptied in place", bundle: .module)
                    .font(.headline)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(logs) { log in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: log.title)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: log.id.path(percentEncoded: false)))
                        Spacer(minLength: 8)
                        Text(verbatim: formattedBytes(log.size))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                }
            }
            .padding(.leading, 2)
            Divider()
            HStack {
                Spacer()
                Text("Total \(formattedBytes(total))", bundle: .module)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
        }
    }
}
