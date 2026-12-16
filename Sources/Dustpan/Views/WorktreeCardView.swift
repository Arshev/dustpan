import DustpanCore
import SwiftUI

struct WorktreeCardView: View {
    let model: AppModel
    @State private var isExpanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.fixedNow) private var fixedNow

    private var items: [WorktreeItem] { model.report?.items ?? [] }

    private var rowTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                header
                if isExpanded, model.report != nil {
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
                Image(systemName: "arrow.triangle.branch")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                Text("Worktrees", bundle: .module)
                    .font(.headline)
                Spacer()
                if model.report != nil {
                    Text("\(model.selection.count) selected", bundle: .module)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText())
                    Text(verbatim: formattedBytes(model.worktreeFoundBytes))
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
        .disabled(model.report == nil)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            Divider()
            if items.isEmpty {
                Text("No worktrees found", bundle: .module)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            }
            ForEach(items) { item in
                WorktreeRowView(
                    item: item, isSelected: model.selection.contains(item.id),
                    toggle: { model.toggle(item.id) })
                    .disabled(model.phase == .scanning || model.phase == .cleaning)
                    .transition(rowTransition)
                if item.id != items.last?.id {
                    Divider().padding(.leading, 44)
                }
            }
        }
    }

    /// What the scan could not do or judge, in display order.
    enum Note: Equatable {
        case gitMissing, prCheckOff, ghMissing, prCheckFailed(String), remoteDataAge(days: Int)
        case remoteDataNeverFetched, usageCheckFailed, skipped(Int)
    }

    static func notes(for report: WorktreeScanReport, now: Date) -> [Note] {
        var notes: [Note] = []
        if report.missingTool != nil { notes.append(.gitMissing) }
        switch report.prCheck {
        case .checked: break
        case .disabled: notes.append(.prCheckOff)
        case .ghMissing: notes.append(.ghMissing)
        case .failed(let reason): notes.append(.prCheckFailed(reason))
        }
        if let fetched = report.remoteRefsFetchedAt {
            let days = Int(now.timeIntervalSince(fetched) / 86_400)
            if days >= 1 { notes.append(.remoteDataAge(days: days)) }
        } else if report.items.contains(where: { if case .registered = $0.kind { true } else { false } }) {
            // Merged and pushed are judged by the remote refs on disk: say they were never fetched.
            notes.append(.remoteDataNeverFetched)
        }
        if report.usageCheckFailed { notes.append(.usageCheckFailed) }
        if !report.skipped.isEmpty { notes.append(.skipped(report.skipped.count)) }
        return notes
    }

    @ViewBuilder private var notes: some View {
        // Only when there is something to say: an empty stack would still add the card's spacing.
        if let report = model.report, case let notes = Self.notes(for: report, now: fixedNow ?? Date()),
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
        case .gitMissing: self.note("xmark.octagon", Text("git not found", bundle: .module))
        case .prCheckOff: self.note("info.circle", Text("Pull request check is off", bundle: .module))
        case .ghMissing:
            self.note("info.circle", Text("Pull requests not checked: gh is not installed", bundle: .module))
        case .prCheckFailed(let reason):
            self.note("exclamationmark.triangle", Text("Pull requests not checked: \(reason)", bundle: .module))
        case .remoteDataAge(let days):
            self.note("clock.arrow.circlepath", Text("Remote data is \(days) days old", bundle: .module))
        case .remoteDataNeverFetched:
            self.note("clock.arrow.circlepath", Text("Remote data was never fetched", bundle: .module))
        case .usageCheckFailed:
            self.note(
                "exclamationmark.triangle",
                Text("Could not check running processes, so nothing was preselected", bundle: .module))
        case .skipped(let count):
            self.note(
                "exclamationmark.triangle",
                Text("\(count) repositories or worktrees could not be read", bundle: .module))
        }
    }

    private func note(_ symbol: String, _ text: Text) -> some View {
        Label { text } icon: { Image(systemName: symbol).accessibilityHidden(true) }
    }
}
