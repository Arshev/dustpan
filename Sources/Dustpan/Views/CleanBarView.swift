import DustpanCore
import SwiftUI

struct CleanBarView: View {
    let bytes: Int64
    let isCleaning: Bool
    /// nil when cleaning is not possible now (nothing selected, or not on the results): the button stays inactive.
    let action: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            action?()
        } label: {
            Group {
                if isCleaning {
                    Text("Cleaning…", bundle: .module)
                } else {
                    Text("Clean \(formattedBytes(bytes))", bundle: .module)
                }
            }
            .monospacedDigit()
            .contentTransition(reduceMotion ? .opacity : .numericText())
            .frame(minWidth: 180)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(action == nil)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// What the last cleanup really did: space freed on the disk, what waits in the Trash, branches and commits
/// kept, and every failure by item.
struct CleanupResultView: View {
    let report: CleanupReport
    /// Items as they were when cleaned, to name them after the rescan dropped them.
    let items: [URL: WorktreeItem]
    @State private var shownFreed: Int64 = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let counterSteps = 14

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Freed \(formattedBytes(shownFreed))", bundle: .module)
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(shownFreed)))
            }
            if report.trashedBytes > 0 {
                line("trash", Text("\(formattedBytes(report.trashedBytes)) in Trash — space returns after you empty it", bundle: .module))
            }
            ForEach(report.results, id: \.id) { result in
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
        .task(id: report) { await countUp() }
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
            ForEach(Array(outcome.problems.enumerated()), id: \.offset) { _, problem in
                line(
                    "exclamationmark.triangle", Text("Problem after removing \(title): \(problem)", bundle: .module),
                    tint: .orange)
            }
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
        case .failed(let detail): detail
        }
    }

    /// Counts up to the freed amount; with Reduce Motion the final figure appears at once.
    private func countUp() async {
        let target = report.freedBytes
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
