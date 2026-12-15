import DustpanCore
import SwiftUI

struct DatabaseRowView: View {
    let item: DatabaseItem
    let isSelected: Bool
    /// False when the worktrees could not all be read: "no naming convention" would then be a guess.
    let linksChecked: Bool
    let toggle: () -> Void

    /// Which worktree or branch the database name points to. Always a guess, so the row says "looks like".
    enum Link: Equatable {
        case worktree(repo: String, folder: String)
        case branch(String)
        /// More than one owner: their names, comma-separated.
        case several(String)
    }

    static func link(of status: DatabaseLinkStatus) -> Link? {
        guard case .linked(let owners) = status, let only = owners.first else { return nil }
        guard owners.count == 1 else { return .several(owners.map(name).joined(separator: ", ")) }
        if let folder = only.worktreePath?.lastPathComponent { return .worktree(repo: only.repoName, folder: folder) }
        if let branch = only.branch { return .branch(branch) }
        return .several(only.repoName)
    }

    /// The worktree folder, else the branch, else the repository.
    private static func name(_ owner: DatabaseOwner) -> String {
        owner.worktreePath?.lastPathComponent ?? owner.branch ?? owner.repoName
    }

    private var badges: [DatabaseBadge] {
        item.verdict.badges
            .filter { badge in
                switch badge {
                case .linked, .ambiguous, .sizeUnknown: false  // said by the link line and by "—"
                case .unlinked: linksChecked
                case .dumpFirst: item.verdict.selectable  // only says what deleting would do
                default: true
                }
            }
            .sorted { $0.rank < $1.rank }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Toggle(isOn: Binding(get: { isSelected }, set: { _ in toggle() })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    subtitle
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 4)
            }
            .toggleStyle(.checkbox)
            .disabled(!item.verdict.selectable)

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                ForEach(badges, id: \.self) { DatabaseBadgeView(badge: $0) }
            }

            Group {
                if item.row.size == nil {
                    Text(verbatim: "—").foregroundStyle(.tertiary)
                } else {
                    Text(verbatim: formattedBytes(item.size)).foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .frame(minWidth: 56, alignment: .trailing)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .help(Text(verbatim: "\(item.id.server.socketDirectory.path(percentEncoded: false))/.s.PGSQL.\(item.id.server.port)"))
    }

    /// "Postgres 17 · 5434", then the guessed link.
    private var subtitle: Text {
        let server = Text(verbatim: serverLabel(item))
        guard let link = Self.link(of: item.status) else { return server }
        let linkText: Text =
            switch link {
            case .worktree(let repo, let folder): Text("looks like \(repo) / \(folder)", bundle: .module)
            case .branch(let branch): Text("looks like branch \(branch)", bundle: .module)
            case .several(let names): Text("looks like: \(names)", bundle: .module)
            }
        return server + Text(verbatim: " · ") + linkText
    }
}

private struct DatabaseBadgeView: View {
    let badge: DatabaseBadge

    var body: some View {
        BadgeCapsule(symbol: badge.symbol, tone: badge.tone) { label }
    }

    @ViewBuilder private var label: some View {
        switch badge {
        case .orphan: Text("orphan", bundle: .module)
        case .projectBase: Text("project database", bundle: .module)
        case .unlinked: Text("no naming convention", bundle: .module)
        case .inUse: Text("in use", bundle: .module)
        case .noPermission: Text("no permission", bundle: .module)
        case .dumpFirst: Text("dump to Trash", bundle: .module)
        case .linked, .ambiguous, .sizeUnknown: EmptyView()
        }
    }
}

extension DatabaseBadge {
    /// Display order: what blocks the drop first, then why it is a candidate, then what deleting does.
    fileprivate var rank: Int {
        switch self {
        case .inUse: 0
        case .noPermission: 1
        case .projectBase: 2
        case .orphan: 3
        case .unlinked: 4
        case .linked: 5
        case .ambiguous: 6
        case .sizeUnknown: 7
        case .dumpFirst: 8
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .orphan: "questionmark.circle"
        case .projectBase: "house"
        case .unlinked: "tag.slash"
        case .inUse: "circle.fill"
        case .noPermission: "lock.fill"
        case .dumpFirst: "arrow.down.doc"
        case .linked, .ambiguous, .sizeUnknown: "circle"
        }
    }

    fileprivate var tone: BadgeTone {
        switch self {
        case .inUse: .busy
        case .noPermission, .projectBase: .absent
        case .orphan, .unlinked, .linked, .ambiguous, .sizeUnknown, .dumpFirst: .neutral
        }
    }
}

/// "Postgres 17 · 5432": a product name and two numbers, the same in every language (and the port never grouped).
func serverLabel(_ item: DatabaseItem) -> String {
    "Postgres \(item.serverMajor) · \(item.id.server.port)"
}
