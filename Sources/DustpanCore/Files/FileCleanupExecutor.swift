import Foundation

public struct FileCleanupResult: Equatable, Sendable {
    public var id: URL
    public var title: String
    /// Set when the item was cleaned.
    public var outcome: FileOutcome?
    public var error: FileFailure?
    /// The item lies inside another selected item or inside a tree removed by the same cleanup: it goes with that
    /// one and was not touched on its own.
    public var skippedAsNested: Bool

    public init(
        id: URL, title: String, outcome: FileOutcome? = nil, error: FileFailure? = nil, skippedAsNested: Bool = false
    ) {
        self.id = id
        self.title = title
        self.outcome = outcome
        self.error = error
        self.skippedAsNested = skippedAsNested
    }
}

public struct FileCleanupReport: Equatable, Sendable {
    public var results: [FileCleanupResult]
    public var freeBefore: Int64
    public var freeAfter: Int64
    /// Bytes of the items moved to the Trash; they are freed only when the Trash is emptied. Truncated logs and
    /// deleted simulators are not counted here.
    public var trashedBytes: Int64

    public var freedBytes: Int64 { max(0, freeAfter - freeBefore) }

    public init(results: [FileCleanupResult], freeBefore: Int64, freeAfter: Int64, trashedBytes: Int64) {
        self.results = results
        self.freeBefore = freeBefore
        self.freeAfter = freeAfter
        self.trashedBytes = trashedBytes
    }
}

/// Cleans the selected file items one by one, outermost first, against one fresh usage snapshot. A failing item
/// does not stop the others; results come back in the given order.
public struct FileCleanupExecutor: Sendable {
    private let remover: FileRemover
    private let usage: any UsageSnapshotting
    private let freeSpaceAt: URL

    public init(remover: FileRemover, usage: any UsageSnapshotting, freeSpaceAt: URL) {
        self.remover = remover
        self.usage = usage
        self.freeSpaceAt = freeSpaceAt
    }

    /// `alsoRemoved` — пути, которые в этой же очистке уходят целиком (выбранные деревья Worktree): элементы внутри
    /// них пропускаются как вложенные.
    public func clean(_ items: [FileItem], alsoRemoved: [URL]) async -> FileCleanupReport {
        let before = try? FreeSpace.available(at: freeSpaceAt)
        let snapshot = await usage.snapshot()
        let ids = items.map { normalizedPath($0.id.path(percentEncoded: false)) }
        // Both spellings of a removed tree: the lexical one and, when it still exists, its realpath.
        let removed = alsoRemoved.flatMap { url -> [URL] in
            let lexical = normalizedPath(url.path(percentEncoded: false))
            return [lexical] + (canonicalURL(lexical).map { [$0] } ?? [])
        }

        // R5: outermost first (fewer path components; equal paths in input order), so every selected item that
        // contains another one has its result before the inner one is considered.
        let order = ids.indices.sorted {
            let (a, b) = (ids[$0].pathComponents.count, ids[$1].pathComponents.count)
            return a != b ? a < b : $0 < $1
        }
        var byIndex: [Int: FileCleanupResult] = [:]
        var trashedBytes: Int64 = 0
        for index in order {
            let item = items[index], id = ids[index]
            // Skipped when a removed tree takes it, or a selected item holding it (or an earlier copy of the same
            // path) was cleaned. Inside one that failed, it runs with its own checks.
            let takenByOuter = ids.indices.contains { other in
                other != index && byIndex[other]?.outcome != nil
                    && (isStrictlyInside(id, ids[other]) || (other < index && ids[other] == id))
            }
            if takenByOuter || removed.contains(where: { $0 == id || isStrictlyInside(id, $0) }) {
                byIndex[index] = FileCleanupResult(id: item.id, title: item.title, skippedAsNested: true)
                continue
            }
            do {
                let outcome = try await remover.remove(item, usage: snapshot)
                if item.action == .trash { trashedBytes += item.size }
                byIndex[index] = FileCleanupResult(id: item.id, title: item.title, outcome: outcome)
            } catch {
                let failure = error as? FileFailure ?? .trashFailed(error.localizedDescription)
                byIndex[index] = FileCleanupResult(id: item.id, title: item.title, error: failure)
            }
        }
        // Reported in the order given.
        let results = items.indices.compactMap { byIndex[$0] }

        let after = try? FreeSpace.available(at: freeSpaceAt)
        // An unmeasured side counts as unchanged: better "0 freed" than a made-up number.
        let freeBefore = before ?? after ?? 0
        return FileCleanupReport(
            results: results, freeBefore: freeBefore, freeAfter: after ?? freeBefore, trashedBytes: trashedBytes)
    }
}

/// Only the outermost of `paths`, in their first order: a path inside another one (by whole path components) is
/// dropped, and a repeated path is kept once.
public func withoutNested(_ paths: [URL]) -> [URL] {
    let normalized = paths.map { normalizedPath($0.path(percentEncoded: false)) }
    let kept = outermostIndices(normalized.map(\.pathComponents))
    return normalized.indices.filter { kept.contains($0) }.map { normalized[$0] }
}

/// The summed sizes of the outermost paths: a path inside another one counts with it, a repeated path once (its
/// first size). The same rule as `withoutNested`, in O(n log n).
public func outermostTotal(_ sized: [(URL, Int64)]) -> Int64 {
    let components = sized.map { normalizedPath($0.0.path(percentEncoded: false)).pathComponents }
    return outermostIndices(components).reduce(0) { $0 + sized[$1].1 }
}

/// Indices of the outermost paths, given as component arrays; of equal paths the first one. Sorted by components,
/// a path comes right after its ancestors and before anything outside them, so everything inside a kept path follows
/// it without a gap: one pass against the last kept path decides. O(n log n) comparisons of component arrays.
private func outermostIndices(_ components: [[String]]) -> Set<Int> {
    let order = components.indices.sorted { a, b in
        let (x, y) = (components[a], components[b])
        for (left, right) in zip(x, y) where left != right { return left < right }
        return x.count != y.count ? x.count < y.count : a < b
    }
    var kept = Set<Int>()
    var open: [String]?
    for index in order {
        let path = components[index]
        if let open, path.count >= open.count, Array(path.prefix(open.count)) == open { continue }
        kept.insert(index)
        open = path
    }
    return kept
}
