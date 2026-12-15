import DustpanCore
import SwiftUI

/// What the last cleanup really did: space freed on the disk, what waits in the Trash, branches and commits
/// kept, and every failure by item.
struct CleanupResultView: View {
    let report: CleanupReport
    /// Items as they were when cleaned, to name them after the rescan dropped them.
    let items: [URL: WorktreeItem]
    @State private var shownFreed: Int64 = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let counterSteps = 14

    enum Headline { case allRemoved, someFailed, nothingRemoved }

    /// Partly removed items (problems after the move) count as failures for the headline, not as success.
    static func headline(of report: CleanupReport) -> Headline {
        let removed = report.results.filter { $0.outcome != nil }
        if removed.isEmpty && !report.results.isEmpty { return .nothingRemoved }
        let clean = removed.filter { $0.outcome?.problems.isEmpty == true }
        return clean.count == report.results.count ? .allRemoved : .someFailed
    }

    private var headline: Headline { Self.headline(of: report) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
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
        case .changedSinceConfirmation: String(localized: "Changed since you confirmed — scan again", bundle: .module)
        case .unreadable: String(localized: "a folder inside could not be read", bundle: .module)
        case .gitNotFound: String(localized: "git not found", bundle: .module)
        case .gitFailed(let detail?): detail
        case .gitFailed(nil): String(localized: "git reported an error", bundle: .module)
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
