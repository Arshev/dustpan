import DustpanCore
import SwiftUI

/// The Junk or the Development section, in the style of the worktree card: one row per group, each group expands
/// into its items. Development also shows Docker's disk image, which can only be freed by Docker itself.
struct FileCardView: View {
    let model: AppModel
    let section: FileSection
    @State private var isExpanded = true
    @State private var expandedGroups: Set<FileGroup>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameter expandedGroups: groups shown open at first (all are closed in the app).
    init(model: AppModel, section: FileSection, expandedGroups: Set<FileGroup> = []) {
        self.model = model
        self.section = section
        _expandedGroups = State(initialValue: expandedGroups)
    }

    private var report: FileScanReport? { model.fileReport }
    private var groups: [FileGroup] { model.fileGroups(in: section) }
    private var docker: DockerInfo? { section == .developer ? report?.docker : nil }

    private var rowTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    private var animation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                header
                if isExpanded, report != nil, !groups.isEmpty || docker != nil {
                    rows.transition(rowTransition)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: card)
            .overlay(card.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
            .clipShape(card)

            notes
        }
    }

    private var card: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    /// The chevron, the section checkbox (select all / clear all) and the rest of the row, which expands the card like
    /// the chevron does. The checkbox is its own control, outside the expand buttons.
    private var header: some View {
        HStack(spacing: 12) {
            Button(action: toggleExpanded) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 16, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sectionTitle)
            .disabled(report == nil)

            Toggle(sources: sectionSources, isOn: \.self) {
                Text("Select all", bundle: .module)
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(Text("Select all", bundle: .module))
            // Enabled while it can select something, or clear a hand-picked item.
            .disabled(
                report == nil || model.phase == .scanning || model.phase == .cleaning
                    || (model.sectionSelectableIDs(in: section).isEmpty && model.selectedFileCount(in: section) == 0))

            Button(action: toggleExpanded) { headerLabel }
                .buttonStyle(.plain)
                .disabled(report == nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func toggleExpanded() {
        withAnimation(animation) { isExpanded.toggle() }
    }

    private var sectionTitle: Text {
        section == .junk ? Text("Junk", bundle: .module) : Text("Development", bundle: .module)
    }

    /// Two bindings make the checkbox show mixed, as in a group row: "all selected" and "any selected".
    private var sectionSources: [Binding<Bool>] {
        let state = model.sectionState(section)
        return [
            Binding(get: { state == .on }, set: { _ in model.toggleSection(section) }),
            Binding(get: { state != .off }, set: { _ in }),
        ]
    }

    private var headerLabel: some View {
        HStack(spacing: 12) {
            Image(systemName: section == .junk ? "trash" : "hammer")
                .font(.body.weight(.medium))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            sectionTitle.font(.headline)
            Spacer()
            if report != nil {
                Text("\(model.selectedFileCount(in: section)) selected", bundle: .module)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText())
                Text(verbatim: formattedBytes(model.fileFoundBytes(in: section)))
                    .font(.body.weight(.medium))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText())
            } else {
                Text(verbatim: "—").foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }

    private var rows: some View {
        VStack(spacing: 0) {
            Divider()
            ForEach(groups, id: \.self) { group in
                FileGroupRowView(
                    model: model, group: group, isExpanded: expandedGroups.contains(group),
                    toggleExpanded: {
                        withAnimation(animation) {
                            if expandedGroups.remove(group) == nil { expandedGroups.insert(group) }
                        }
                    })
                    .disabled(model.phase == .scanning || model.phase == .cleaning)
                    .transition(rowTransition)
                if group != groups.last || docker != nil {
                    Divider().padding(.leading, 16)
                }
            }
            if let docker {
                DockerRow(docker: docker)
            }
        }
    }

    /// What the scan could not do or judge, in display order.
    enum Note: Equatable {
        /// The lsof and ps snapshot failed: everything counts as in use.
        case probeFailed
        case fullDiskAccess
        case skipped(Int)
        case notFound(String)
    }

    /// The Junk card speaks for the scan as a whole (in-use check, access, unreadable folders); Development names the
    /// developer tools it could not find.
    /// - Parameter gitShownElsewhere: the worktree card already says git is missing: not said twice.
    static func notes(for report: FileScanReport, section: FileSection, gitShownElsewhere: Bool = false) -> [Note] {
        switch section {
        case .junk:
            var notes: [Note] = []
            // "lsof" stands for the whole in-use probe (lsof and ps).
            if report.missingTools.contains("lsof") { notes.append(.probeFailed) }
            if report.needsFullDiskAccess { notes.append(.fullDiskAccess) }
            if !report.skipped.isEmpty { notes.append(.skipped(report.skipped.count)) }
            return notes
        case .developer:
            return report.missingTools
                .filter { $0 != "lsof" && !(gitShownElsewhere && $0 == "git") }
                .map(Note.notFound)
        // The Apps section has its own card; `FileCardView` is never shown for it.
        case .apps:
            return []
        }
    }

    @ViewBuilder private var notes: some View {
        // Only when there is something to say: an empty stack would still add the card's spacing.
        if let report,
            case let notes = Self.notes(
                for: report, section: section, gitShownElsewhere: model.report?.missingTool != nil),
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
        case .probeFailed:
            self.note(
                "exclamationmark.triangle",
                Text("Could not check what programs keep open — nothing selected", bundle: .module))
        case .fullDiskAccess:
            Label {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Full Disk Access needed to see everything", bundle: .module)
                    Button {
                        model.openFullDiskAccessSettings()
                    } label: {
                        Text("Open Settings", bundle: .module)
                    }
                    .buttonStyle(.link)
                    // The notes are secondary; the link must still look like one.
                    .foregroundStyle(.tint)
                }
            } icon: {
                Image(systemName: "lock").accessibilityHidden(true)
            }
        case .skipped(let count):
            self.note("exclamationmark.triangle", Text("\(count) folders skipped", bundle: .module))
        case .notFound(let tool):
            self.note("xmark.octagon", Text("\(tool) not found", bundle: .module))
        }
    }

    private func note(_ symbol: String, _ text: Text) -> some View {
        Label { text } icon: { Image(systemName: symbol).accessibilityHidden(true) }
    }
}

/// Docker's disk image: shown, never selectable; only Docker can give the space back.
private struct DockerRow: View {
    let docker: DockerInfo

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "shippingbox")
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text("Docker.raw takes \(formattedBytes(docker.allocatedBytes)). To free it: docker system prune", bundle: .module)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        // Under the group icons: past the row padding, the chevron and the checkbox of a group row.
        .padding(.leading, 67)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .help(Text(verbatim: docker.path.path(percentEncoded: false)))
    }
}
