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

/// Cleans the selected file items one by one, in the given order, against one fresh usage snapshot. A failing
/// item does not stop the others.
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

        let insideSelected = nestedIndices(ids)

        var results: [FileCleanupResult] = []
        var trashedBytes: Int64 = 0
        for (index, item) in items.enumerated() {
            let id = ids[index]
            if insideSelected.contains(index) || removed.contains(where: { $0 == id || isStrictlyInside(id, $0) }) {
                results.append(FileCleanupResult(id: item.id, title: item.title, skippedAsNested: true))
                continue
            }
            do {
                let outcome = try await remover.remove(item, usage: snapshot)
                if item.action == .trash { trashedBytes += item.size }
                results.append(FileCleanupResult(id: item.id, title: item.title, outcome: outcome))
            } catch {
                let failure = error as? FileFailure ?? .trashFailed(error.localizedDescription)
                results.append(FileCleanupResult(id: item.id, title: item.title, error: failure))
            }
        }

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
    let nested = nestedIndices(normalized)
    return normalized.indices.filter { !nested.contains($0) }.map { normalized[$0] }
}

/// Indices of the normalized `paths` that lie strictly inside another one, or repeat an earlier one.
private func nestedIndices(_ paths: [URL]) -> Set<Int> {
    Set(
        paths.indices.filter { index in
            paths.indices.contains { other in
                other != index
                    && (isStrictlyInside(paths[index], paths[other]) || (other < index && paths[other] == paths[index]))
            }
        })
}
