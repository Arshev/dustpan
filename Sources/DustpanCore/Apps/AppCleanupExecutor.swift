import Foundation

public struct AppCleanupResult: Equatable, Sendable {
    public var id: URL
    public var name: String
    /// Where the package went in the Trash, when known; set only with no `error`.
    public var trashedTo: URL?
    public var error: AppFailure?
    /// One entry per selected leftover, in the scan's order. When the package stayed, each has no outcome, no error and
    /// is not nested: its files were left.
    public var leftovers: [FileCleanupResult]

    public init(
        id: URL, name: String, trashedTo: URL? = nil, error: AppFailure? = nil, leftovers: [FileCleanupResult] = []
    ) {
        self.id = id
        self.name = name
        self.trashedTo = trashedTo
        self.error = error
        self.leftovers = leftovers
    }
}

public struct AppCleanupReport: Equatable, Sendable {
    public var results: [AppCleanupResult]
    public var freeBefore: Int64
    public var freeAfter: Int64
    /// Bytes of the packages and leftovers moved to the Trash, each path counted once.
    public var trashedBytes: Int64

    public var freedBytes: Int64 { max(0, freeAfter - freeBefore) }

    public init(results: [AppCleanupResult], freeBefore: Int64, freeAfter: Int64, trashedBytes: Int64) {
        self.results = results
        self.freeBefore = freeBefore
        self.freeAfter = freeAfter
        self.trashedBytes = trashedBytes
    }
}

/// Removes the chosen applications one by one against one fresh usage snapshot: the package first, its leftovers
/// only when the package has gone (ruling 11). A failing application does not stop the others.
public struct AppCleanupExecutor: Sendable {
    private let remover: AppRemover
    private let files: FileRemover
    private let usage: any UsageSnapshotting
    private let freeSpaceAt: URL

    public init(remover: AppRemover, files: FileRemover, usage: any UsageSnapshotting, freeSpaceAt: URL) {
        self.remover = remover
        self.files = files
        self.usage = usage
        self.freeSpaceAt = freeSpaceAt
    }

    /// `leftovers[app.id]` — выбранные хвосты приложения; `alsoRemoved` — пути, ушедшие на шаге файлов.
    public func clean(_ apps: [AppItem], leftovers: [URL: [AppLeftover]], alsoRemoved: [URL]) async -> AppCleanupReport {
        let before = try? FreeSpace.available(at: freeSpaceAt)
        let snapshot = await usage.snapshot()
        let removed = alsoRemoved.flatMap { url -> [URL] in
            let lexical = normalizedPath(url.path(percentEncoded: false))
            return [lexical] + (canonicalURL(lexical).map { [$0] } ?? [])
        }
        var results: [AppCleanupResult] = []
        var trashed: [(URL, Int64)] = []
        for app in apps {
            let selected = Self.selected(for: app, in: leftovers)
            var result = AppCleanupResult(id: app.id, name: app.info.name)
            do {
                result.trashedTo = try await remover.removeBundle(app, usage: snapshot)
                trashed.append((app.id, app.bundleSize))
            } catch {
                result.error = error as? AppFailure ?? .recycleFailed(error.localizedDescription)
                result.leftovers = selected.map { FileCleanupResult(id: $0.item.id, title: $0.item.title) }
                results.append(result)
                continue
            }
            let (leftoverResults, leftoverTrashed) = await cleanLeftovers(selected, removed: removed, usage: snapshot)
            result.leftovers = leftoverResults
            trashed += leftoverTrashed
            results.append(result)
        }
        let after = try? FreeSpace.available(at: freeSpaceAt)
        let freeBefore = before ?? after ?? 0
        return AppCleanupReport(
            results: results, freeBefore: freeBefore, freeAfter: after ?? freeBefore, trashedBytes: outermostTotal(trashed))
    }

    /// The caller names leftovers only by id: what is removed is the scan's own item for that id, selectable, going
    /// to the Trash from the Leftovers group, once each and in the scan's order. Stray ids are ignored.
    private static func selected(for app: AppItem, in leftovers: [URL: [AppLeftover]]) -> [AppLeftover] {
        let requested = Set((leftovers[app.id] ?? []).map(\.id))
        var seen = Set<URL>()
        return app.leftovers.filter {
            requested.contains($0.id) && $0.item.selectable && $0.item.action == .trash
                && $0.item.group == .appLeftovers && seen.insert($0.id).inserted
        }
    }

    /// Outermost first; a leftover taken by `removed`, or inside a leftover that was cleaned, goes with it.
    private func cleanLeftovers(
        _ selected: [AppLeftover], removed: [URL], usage: UsageSnapshot
    ) async -> ([FileCleanupResult], [(URL, Int64)]) {
        let ids = selected.map { normalizedPath($0.item.id.path(percentEncoded: false)) }
        let order = ids.indices.sorted {
            let (a, b) = (ids[$0].pathComponents.count, ids[$1].pathComponents.count)
            return a != b ? a < b : $0 < $1
        }
        var byIndex: [Int: FileCleanupResult] = [:]
        var trashed: [(URL, Int64)] = []
        for index in order {
            let item = selected[index].item, id = ids[index]
            let takenByOuter = ids.indices.contains { other in
                other != index && byIndex[other]?.outcome != nil && isStrictlyInside(id, ids[other])
            }
            if takenByOuter || removed.contains(where: { $0 == id || isStrictlyInside(id, $0) }) {
                byIndex[index] = FileCleanupResult(id: item.id, title: item.title, skippedAsNested: true)
                continue
            }
            do {
                let outcome = try await files.remove(item, usage: usage)
                if item.action == .trash { trashed.append((id, item.size)) }
                byIndex[index] = FileCleanupResult(id: item.id, title: item.title, outcome: outcome)
            } catch {
                let failure = error as? FileFailure ?? .trashFailed(error.localizedDescription)
                byIndex[index] = FileCleanupResult(id: item.id, title: item.title, error: failure)
            }
        }
        return (selected.indices.compactMap { byIndex[$0] }, trashed)
    }
}
