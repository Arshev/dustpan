import AppKit
import DustpanCore
import SwiftUI

/// The Apps section: installed applications, biggest first, each expanding into its leftovers in `~/Library`.
/// Nothing is preselected here, and the header counts only what is selected (ruling 14): an installed application
/// is not junk.
struct AppsCardView: View {
    let model: AppModel
    @State private var isExpanded = true
    @State private var expandedApps: Set<URL>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameter expandedApps: applications shown open at first (all are closed in the app).
    init(model: AppModel, expandedApps: Set<URL> = []) {
        self.model = model
        _expandedApps = State(initialValue: expandedApps)
    }

    private var report: AppScanReport? { model.appReport }
    private var apps: [AppItem] { report?.items ?? [] }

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
                if isExpanded, !apps.isEmpty {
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
            withAnimation(animation) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
                Image(systemName: "square.grid.2x2")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                Text("Apps", bundle: .module)
                    .font(.headline)
                Spacer()
                if report != nil {
                    Text("\(apps.count) apps", bundle: .module)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if model.selectedAppBytes > 0 {
                        Text("\(formattedBytes(model.selectedAppBytes)) selected", bundle: .module)
                            .font(.body.weight(.medium))
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .opacity : .numericText())
                    }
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

    private var rows: some View {
        VStack(spacing: 0) {
            Divider()
            ForEach(apps) { app in
                AppRowView(
                    app: app, isSelected: model.appSelection.contains(app.id),
                    selectedLeftovers: model.appLeftoverSelection, isExpanded: expandedApps.contains(app.id),
                    toggleExpanded: {
                        withAnimation(animation) {
                            if expandedApps.remove(app.id) == nil { expandedApps.insert(app.id) }
                        }
                    },
                    toggle: {
                        model.toggleApp(app.id)
                        withAnimation(animation) {
                            expandedApps = Self.expanded(expandedApps, after: app.id, selection: model.appSelection)
                        }
                    },
                    toggleLeftover: { model.toggleLeftover($0) },
                    quit: { Task { await model.quitApp(app.id) } })
                    .disabled(model.phase == .scanning || model.phase == .cleaning)
                    .transition(rowTransition)
                if app.id != apps.last?.id {
                    Divider().padding(.leading, 16)
                }
            }
        }
    }

    /// Selecting an application opens it, so the leftovers chosen with it are in sight; deselecting leaves it as it is.
    static func expanded(_ expanded: Set<URL>, after toggled: URL, selection: Set<URL>) -> Set<URL> {
        selection.contains(toggled) ? expanded.union([toggled]) : expanded
    }

    /// What the scan could not do or judge, in display order.
    enum Note: Equatable {
        /// The lsof and ps snapshot failed: nothing can be selected.
        case probeFailed
        case skipped(Int)
    }

    static func notes(for report: AppScanReport) -> [Note] {
        var notes: [Note] = []
        if report.probeFailed { notes.append(.probeFailed) }
        if !report.skipped.isEmpty { notes.append(.skipped(report.skipped.count)) }
        return notes
    }

    @ViewBuilder private var notes: some View {
        // Only when there is something to say: an empty stack would still add the card's spacing.
        if let report, case let notes = Self.notes(for: report), !notes.isEmpty {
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
            // The same words as the Junk card: the same probe failed.
            self.note(
                "exclamationmark.triangle",
                Text("Could not check what programs keep open — nothing selected", bundle: .module))
        case .skipped(let count):
            self.note("exclamationmark.triangle", Text("\(count) folders skipped", bundle: .module))
        }
    }

    private func note(_ symbol: String, _ text: Text) -> some View {
        Label { text } icon: { Image(systemName: symbol).accessibilityHidden(true) }
    }
}

private struct AppIconKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (URL) -> NSImage = {
        NSWorkspace.shared.icon(forFile: $0.path(percentEncoded: false))
    }
}

extension EnvironmentValues {
    /// The icon of an application package: Finder's in the app; screenshot tests pass a symbol, never a real
    /// application's icon.
    var appIcon: @MainActor @Sendable (URL) -> NSImage {
        get { self[AppIconKey.self] }
        set { self[AppIconKey.self] = newValue }
    }
}
