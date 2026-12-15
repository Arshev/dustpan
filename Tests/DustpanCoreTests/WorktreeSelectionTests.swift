import Foundation
import Testing

@testable import DustpanCore

/// The canonical id shape the scan produces (`normalizedPath`): no trailing slash.
private func url(_ path: String) -> URL { URL(filePath: path, directoryHint: .notDirectory) }

private func item(
    _ path: String, size: Int64, preselected: Bool = false, action: WorktreeAction = .trashOnly
) -> WorktreeItem {
    WorktreeItem(
        id: url(path), repoName: "repo", kind: .unknownToGit, size: size, pr: nil,
        verdict: WorktreeVerdict(badges: [.unknownToGit], preselected: preselected, action: action))
}

@Suite struct WorktreeSelectionTests {
    @Test func preselectsOnlyPreselectedItemsWithAnAction() {
        let items = [
            item("/tmp/dustpan-sel/a", size: 1, preselected: true),
            item("/tmp/dustpan-sel/b", size: 1),
            // A verdict that says "preselected" but offers no action must still not be selected.
            item("/tmp/dustpan-sel/c", size: 1, preselected: true, action: .none),
        ]
        #expect(WorktreeSelection.preselected(items) == [url("/tmp/dustpan-sel/a")])
    }

    @Test func toggleAddsAndRemoves() {
        let items = [item("/tmp/dustpan-sel/a", size: 1)]
        let id = url("/tmp/dustpan-sel/a")
        let on = WorktreeSelection.toggle(id, in: [], items: items)
        #expect(on == [id])
        #expect(WorktreeSelection.toggle(id, in: on, items: items).isEmpty)
    }

    @Test func itemWithoutActionCannotBeToggled() {
        let items = [item("/tmp/dustpan-sel/busy", size: 1, action: .none)]
        #expect(WorktreeSelection.toggle(url("/tmp/dustpan-sel/busy"), in: [], items: items).isEmpty)
    }

    @Test func unknownIdCannotBeToggled() {
        let items = [item("/tmp/dustpan-sel/a", size: 1)]
        #expect(WorktreeSelection.toggle(url("/tmp/dustpan-sel/gone"), in: [], items: items).isEmpty)
    }

    @Test func nestedSelectionIsCountedOnce() {
        let items = [
            item("/tmp/dustpan-sel/outer", size: 100),
            item("/tmp/dustpan-sel/outer/inner", size: 30),
            item("/tmp/dustpan-sel/other", size: 5),
        ]
        let all = Set(items.map(\.id))
        #expect(WorktreeSelection.totalSize(all, items: items) == 105)
        // The inner item alone counts on its own.
        #expect(WorktreeSelection.totalSize([url("/tmp/dustpan-sel/outer/inner")], items: items) == 30)
    }

    @Test func siblingWithSharedPrefixIsNotNested() {
        let items = [item("/tmp/dustpan-sel/a/b", size: 10), item("/tmp/dustpan-sel/a/bc", size: 7)]
        #expect(WorktreeSelection.totalSize(Set(items.map(\.id)), items: items) == 17)
    }

    @Test func totalIgnoresIdsNotInItems() {
        let items = [item("/tmp/dustpan-sel/a", size: 10)]
        #expect(WorktreeSelection.totalSize([url("/tmp/dustpan-sel/a"), url("/tmp/dustpan-sel/gone")], items: items) == 10)
    }

    @Test func reconcileDropsGoneAndUnselectableItems() {
        let kept = url("/tmp/dustpan-sel/kept")
        let nowBusy = url("/tmp/dustpan-sel/busy")
        let gone = url("/tmp/dustpan-sel/gone")
        // After a rescan: `gone` disappeared, `busy` became in use (no action).
        let rescanned = [item("/tmp/dustpan-sel/kept", size: 1), item("/tmp/dustpan-sel/busy", size: 1, action: .none)]
        #expect(WorktreeSelection.reconcile([kept, nowBusy, gone], with: rescanned) == [kept])
    }
}
