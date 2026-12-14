import Foundation

/// The selection rules the cleanup relies on: only items with an action can be selected, and sizes of
/// nested items are not counted twice. Pure: no filesystem.
public struct WorktreeSelection {
    /// Items the rules preselect; an item without an action is never selected, whatever the verdict says.
    public static func preselected(_ items: [WorktreeItem]) -> Set<URL> {
        Set(items.filter { $0.verdict.preselected && isSelectable($0) }.map(\.id))
    }

    /// Flips `id`; an unknown id or an item without an action leaves the selection unchanged.
    public static func toggle(_ id: URL, in selection: Set<URL>, items: [WorktreeItem]) -> Set<URL> {
        guard let item = items.first(where: { $0.id == id }), isSelectable(item) else { return selection }
        var result = selection
        if result.remove(id) == nil { result.insert(id) }
        return result
    }

    /// Bytes of the selected items; an item inside another selected item (boundary at "/") is counted once.
    public static func totalSize(_ ids: Set<URL>, items: [WorktreeItem]) -> Int64 {
        let selected = items.filter { ids.contains($0.id) }
        return selected
            .filter { item in !selected.contains { $0.id != item.id && isInside(item.id, $0.id) } }
            .reduce(0) { $0 + $1.size }
    }

    /// Keeps only ids that are still present and still selectable (after a rescan).
    public static func reconcile(_ selection: Set<URL>, with items: [WorktreeItem]) -> Set<URL> {
        selection.intersection(items.filter(isSelectable).map(\.id))
    }

    private static func isSelectable(_ item: WorktreeItem) -> Bool { item.verdict.action != .none }

    private static func isInside(_ inner: URL, _ outer: URL) -> Bool {
        let root = outer.path(percentEncoded: false)
        return inner.path(percentEncoded: false).hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}
