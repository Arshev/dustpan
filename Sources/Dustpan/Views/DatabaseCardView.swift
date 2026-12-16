import DustpanCore
import SwiftUI

/// The Postgres databases on the local servers, in the style of the worktree card.
struct DatabaseCardView: View {
    let model: AppModel
    @State private var isExpanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var report: DatabaseScanReport? { model.databaseReport }
    private var items: [DatabaseItem] { report?.items ?? [] }

    private var rowTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                header
                if isExpanded, let report, !items.isEmpty || Self.showsNoServers(report) {
                    rows(report).transition(rowTransition)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: card)
            .overlay(card.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
            .clipShape(card)

            notes
        }
    }

    private var card: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    private var header: some View {
        Button {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.12)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
                Image(systemName: "cylinder.split.1x2")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                Text("Databases (Postgres)", bundle: .module)
                    .font(.headline)
                Spacer()
                if report != nil {
                    Text("\(model.databaseSelection.count) selected", bundle: .module)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText())
                    Text(verbatim: formattedBytes(model.databaseFoundBytes))
                        .font(.body.weight(.medium))
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText())
                } else {
                    Text(verbatim: "—").foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(report == nil)
    }

    private func rows(_ report: DatabaseScanReport) -> some View {
        VStack(spacing: 0) {
            Divider()
            if Self.showsNoServers(report) {
                Text("No local Postgres servers found", bundle: .module)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            }
            ForEach(items) { item in
                DatabaseRowView(
                    item: item, isSelected: model.databaseSelection.contains(item.id),
                    linksChecked: report.inventoryComplete,
                    toggle: { model.toggleDatabase(item.id) })
                    .disabled(model.phase == .scanning || model.phase == .cleaning)
                    .transition(rowTransition)
                if item.id != items.last?.id {
                    Divider().padding(.leading, 44)
                }
            }
        }
    }

    /// psql was found and no server answered on a socket.
    static func showsNoServers(_ report: DatabaseScanReport) -> Bool {
        report.missingTool == nil && report.servers.isEmpty
    }

    /// What the scan could not do or judge, in display order.
    enum Note: Equatable {
        case psqlMissing
        case needsPassword(server: String)
        /// nil: the server said nothing that could be shown.
        case serverFailed(server: String, message: String?)
        case linksNotChecked(LinksGap)
        /// The project folders the owners were read from (ruling R17); nil when there were none.
        case linksGuessed(roots: String?)
        case skippedNonUTF8(Int)
    }

    /// - Parameters:
    ///   - roots: the project folders the scan read the worktrees and branches from.
    ///   - home: paths inside it are shown as `~/…`.
    static func notes(for report: DatabaseScanReport, roots: [URL], home: URL) -> [Note] {
        if report.missingTool != nil { return [.psqlMissing] }
        var notes: [Note] = []
        let servers = report.servers.keys.sorted()
        for server in servers {
            let name = label(of: server, among: servers)
            switch report.servers[server] {
            case .needsPassword: notes.append(.needsPassword(server: name))
            case .failed(let message):
                let shown = message.trimmingCharacters(in: .whitespaces).isEmpty ? nil : message
                notes.append(.serverFailed(server: name, message: shown))
            case .ok, nil: break
            }
        }
        if !report.items.isEmpty {
            notes += LinksGap.all(report.inventoryGaps, home: home).map(Note.linksNotChecked)
            notes.append(.linksGuessed(roots: roots.isEmpty ? nil : pathList(roots.map { displayPath($0, home: home) })))
        }
        if report.skippedNonUTF8 > 0 { notes.append(.skippedNonUTF8(report.skippedNonUTF8)) }
        return notes
    }

    /// "Postgres · 5434"; the socket folder is added only when another server listens on the same port (possible
    /// with `DUSTPAN_PG_SOCKET_DIRS` alone).
    static func label(of server: PostgresServer, among servers: [PostgresServer]) -> String {
        let name = "Postgres · \(server.port)"
        guard servers.contains(where: { $0.port == server.port && $0 != server }) else { return name }
        return "\(name) (\(server.socketDirectory.path(percentEncoded: false)))"
    }

    @ViewBuilder private var notes: some View {
        // Only when there is something to say: an empty stack would still add the card's spacing.
        if let report, case let notes = Self.notes(for: report, roots: model.scannedRoots, home: model.home),
            !notes.isEmpty
        {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    self.note(note)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .transition(.opacity)
        }
    }

    @ViewBuilder private func note(_ note: Note) -> some View {
        switch note {
        case .psqlMissing:
            self.note(
                "xmark.octagon", Text("psql not found — install Postgres.app or Homebrew postgresql", bundle: .module))
        case .needsPassword(let server):
            self.note(
                "lock", Text("\(server): password required — dustpan does not guess passwords", bundle: .module))
        case .serverFailed(let server, let message?):
            self.note("exclamationmark.triangle", Text(verbatim: "\(server): \(message)"))
        case .serverFailed(let server, nil):
            self.note("exclamationmark.triangle", Text("\(server): the server did not answer", bundle: .module))
        case .linksNotChecked(.gitMissing):
            self.note("exclamationmark.triangle", Text("Links not checked: git not found", bundle: .module))
        case .linksNotChecked(.repositories(let paths)):
            self.note("exclamationmark.triangle", Text("Links not checked: git could not read \(paths)", bundle: .module))
        case .linksNotChecked(.folders(let paths)):
            self.note("exclamationmark.triangle", Text("Links not checked: can't read \(paths)", bundle: .module))
        case .linksGuessed(let roots?):
            self.note("info.circle", Text("Links guessed from database names, checked against \(roots)", bundle: .module))
        case .linksGuessed(nil):
            self.note(
                "info.circle", Text("Links guessed from database names; no project folders found", bundle: .module))
        case .skippedNonUTF8(let count):
            self.note(
                "exclamationmark.triangle",
                Text("\(count) databases with non-UTF-8 names are not shown", bundle: .module))
        }
    }

    private func note(_ symbol: String, _ text: Text) -> some View {
        Label { text } icon: { Image(systemName: symbol).accessibilityHidden(true) }
    }
}
