import DustpanCore
import SwiftUI

struct WorktreeRowView: View {
    let item: WorktreeItem
    let isSelected: Bool
    let toggle: () -> Void

    private var badges: [WorktreeBadge] {
        item.verdict.badges.sorted { $0.rank < $1.rank }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Toggle(isOn: Binding(get: { isSelected }, set: { _ in toggle() })) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !badges.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(badges, id: \.self) { BadgeView(badge: $0) }
                        }
                    }
                }
                .padding(.leading, 4)
            }
            .toggleStyle(.checkbox)
            .disabled(item.verdict.action == .none)

            Spacer(minLength: 12)

            Text(verbatim: formattedBytes(item.size))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .help(Text(verbatim: item.id.path(percentEncoded: false)))
    }
}

extension WorktreeItem {
    /// `repo / branch` (or the folder name for a detached tree); a directory unknown to git: its folder name.
    var title: String {
        let folder = id.lastPathComponent
        guard case .registered(let facts, _, _) = kind else { return folder }
        return "\(repoName) / \(facts.entry.branch ?? folder)"
    }
}

/// A small capsule: always a symbol and a word, never color alone.
private struct BadgeView: View {
    let badge: WorktreeBadge

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: badge.symbol)
                .imageScale(.small)
                .accessibilityHidden(true)
            label
        }
        .font(.caption)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .foregroundStyle(badge.tone.foreground)
        .background(badge.tone.background, in: Capsule())
        .fixedSize()
    }

    @ViewBuilder private var label: some View {
        switch badge {
        case .merged: Text("merged", bundle: .module)
        case .prMerged: Text("PR merged", bundle: .module)
        case .prClosed: Text("PR closed", bundle: .module)
        case .prOpen: Text("PR open", bundle: .module)
        case .stale(let days): Text("\(days) days idle", bundle: .module)
        case .unsavedWork: Text("unsaved work", bundle: .module)
        case .inUse: Text("in use", bundle: .module)
        case .detached: Text("detached", bundle: .module)
        case .locked: Text("locked", bundle: .module)
        case .missingDirectory: Text("directory missing", bundle: .module)
        case .unknownToGit: Text("unknown to git", bundle: .module)
        }
    }
}

private enum BadgeTone {
    case neutral, warning, busy, absent

    var foreground: AnyShapeStyle {
        switch self {
        case .neutral: AnyShapeStyle(.secondary)
        case .warning: AnyShapeStyle(Color.orange)
        case .busy: AnyShapeStyle(Color.blue)
        case .absent: AnyShapeStyle(Color.gray)
        }
    }

    var background: AnyShapeStyle {
        switch self {
        case .neutral: AnyShapeStyle(.quaternary.opacity(0.6))
        case .warning: AnyShapeStyle(Color.orange.opacity(0.14))
        case .busy: AnyShapeStyle(Color.blue.opacity(0.12))
        case .absent: AnyShapeStyle(Color.gray.opacity(0.14))
        }
    }
}

extension WorktreeBadge {
    /// Display order: what blocks or endangers the cleanup first, then why it is a candidate.
    fileprivate var rank: Int {
        switch self {
        case .unsavedWork: 0
        case .inUse: 1
        case .locked: 2
        case .missingDirectory: 3
        case .unknownToGit: 4
        case .merged: 5
        case .prMerged: 6
        case .prClosed: 7
        case .prOpen: 8
        case .stale: 9
        case .detached: 10
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .merged: "checkmark.circle"
        case .prMerged: "arrow.triangle.merge"
        case .prClosed: "xmark.circle"
        case .prOpen: "arrow.triangle.pull"
        case .stale: "clock"
        case .unsavedWork: "exclamationmark.triangle.fill"
        case .inUse: "circle.fill"
        case .detached: "smallcircle.filled.circle"
        case .locked: "lock.fill"
        case .missingDirectory: "folder.badge.questionmark"
        case .unknownToGit: "questionmark.folder"
        }
    }

    fileprivate var tone: BadgeTone {
        switch self {
        case .unsavedWork: .warning
        case .inUse, .locked: .busy
        case .missingDirectory, .unknownToGit: .absent
        case .merged, .prMerged, .prClosed, .prOpen, .stale, .detached: .neutral
        }
    }
}
