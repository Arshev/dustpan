import DustpanCore
import SwiftUI

struct WorktreeRowView: View {
    let item: WorktreeItem
    let isSelected: Bool
    let toggle: () -> Void
    @Environment(\.fixedNow) private var fixedNow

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
                    HStack(spacing: 6) {
                        ForEach(badges, id: \.self) { BadgeView(badge: $0) }
                        lastTouched
                    }
                }
                .padding(.leading, 4)
            }
            .toggleStyle(.checkbox)
            .disabled(item.verdict.action == .none)

            Spacer(minLength: 12)

            sizeText(item.size, upperBound: item.sizeIsUpperBound)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .help(Text(verbatim: item.id.path(percentEncoded: false)))
    }
}

extension WorktreeRowView {
    /// When the tree was last touched, for every tree whose directory is there.
    @ViewBuilder fileprivate var lastTouched: some View {
        if case .registered(let facts, _, _) = item.kind, !facts.entry.isPrunable, facts.lastActivity > .distantPast {
            let days = calendarDaysSince(facts.lastActivity, now: fixedNow ?? Date())
            Group {
                switch days {
                case 0: Text("today", bundle: .module)
                case 1: Text("yesterday", bundle: .module)
                default: Text("\(days) days ago", bundle: .module)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .help(Text("Last activity in this worktree", bundle: .module))
        }
    }
}

/// A small capsule: always a symbol and a word, never color alone. Shared by both sections.
struct BadgeCapsule<Label: View>: View {
    let symbol: String
    let tone: BadgeTone
    @ViewBuilder let label: Label

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .imageScale(.small)
                .accessibilityHidden(true)
            label
        }
        .font(.caption)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .foregroundStyle(tone.foreground)
        .background(tone.background, in: Capsule())
        .fixedSize()
    }
}

private struct BadgeView: View {
    let badge: WorktreeBadge

    var body: some View {
        BadgeCapsule(symbol: badge.symbol, tone: badge.tone) { label }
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
        case .containsRepos: Text("other repositories inside", bundle: .module)
        case .movedOrOffline: Text("moved or on a disk that is not connected", bundle: .module)
        }
    }
}

enum BadgeTone {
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
        case .containsRepos: 1
        case .inUse: 2
        case .locked: 3
        case .missingDirectory: 4
        case .movedOrOffline: 5
        case .unknownToGit: 6
        case .merged: 7
        case .prMerged: 8
        case .prClosed: 9
        case .prOpen: 10
        case .stale: 11
        case .detached: 12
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
        case .containsRepos: "shippingbox"
        case .movedOrOffline: "externaldrive.badge.questionmark"
        }
    }

    fileprivate var tone: BadgeTone {
        switch self {
        case .unsavedWork, .containsRepos: .warning
        case .inUse, .locked: .busy
        case .missingDirectory, .unknownToGit, .movedOrOffline: .absent
        case .merged, .prMerged, .prClosed, .prOpen, .stale, .detached: .neutral
        }
    }
}
