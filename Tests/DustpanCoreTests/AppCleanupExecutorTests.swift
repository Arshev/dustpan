import Foundation
import Testing

@testable import DustpanCore

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set(_ value: Bool) { lock.withLock { flag = value } }
    var value: Bool { lock.withLock { flag } }
}

struct AppCleanupExecutorTests {
    private let bundleID = "com.example.sample"

    private struct Bench {
        let home: TempHome
        let apps: URL
        let library: URL
        let recycler: FakeRecycler
        let trash: TestTrash
    }

    private func bench(recycler: FakeRecycler? = nil) throws -> Bench {
        let home = try TempHome()
        return Bench(
            home: home, apps: try home.folder("Applications"), library: try home.folder("Library"),
            recycler: try recycler ?? FakeRecycler(), trash: try TestTrash())
    }

    private func app(_ bench: Bench, _ name: String, id: String, leftovers: [AppLeftover] = []) throws -> AppItem {
        let path = try AppFixture.makeApp(
            in: bench.apps, fileName: name, bundleID: id, name: name, version: "1", payloadBytes: 1000)
        return AppItem(
            id: canonicalURL(path)!, root: bench.apps, info: AppBundleReader.read(path)!, bundleSize: 10_000,
            leftovers: leftovers)
    }

    @discardableResult
    private func leftover(_ bench: Bench, _ relative: String, size: Int64 = 3000) throws -> AppLeftover {
        let url = try bench.home.make("Library/" + relative, size: 100)
        return AppLeftover(
            item: FileItem(
                id: canonicalURL(url)!, group: .appLeftovers, title: relative, size: size, action: .trash,
                allowedRoot: bench.library),
            preselected: true)
    }

    private func executor(_ bench: Bench, running: [RunningApp] = []) -> AppCleanupExecutor {
        AppCleanupExecutor(
            remover: AppRemover(recycler: bench.recycler, running: FakeRunningApps(apps: running)),
            files: FileRemover(
                trash: bench.trash, simulators: SimulatorClient(runner: FakeSimctlDelete(), xcrun: RemoverBench.xcrun)),
            usage: FakeAppUsage(value: UsageSnapshot(paths: ["/nonexistent-dustpan-usage"])), freeSpaceAt: bench.home.url)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    @Test func bundleThenLeftovers() async throws {
        let bench = try bench()
        let cache = try leftover(bench, "Caches/\(bundleID)/data")
        let item = try app(bench, "Sample", id: bundleID, leftovers: [cache])
        // Leftovers go only after the bundle has left: at the time of `recycle` the leftover is still there.
        let leftoverURL = cache.id
        let stillThere = LockedFlag()
        bench.recycler.onRecycle = { _ in
            stillThere.set(FileManager.default.fileExists(atPath: leftoverURL.path(percentEncoded: false)))
        }
        let report = await executor(bench).clean([item], leftovers: [item.id: [cache]], alsoRemoved: [])
        #expect(stillThere.value)
        #expect(bench.recycler.calls == [item.id])
        #expect(report.results.count == 1)
        let result = report.results[0]
        #expect(result.error == nil && result.trashedTo != nil && result.id == item.id && result.name == "Sample")
        #expect(result.leftovers.map(\.id) == [cache.id])
        #expect(result.leftovers[0].outcome?.trashedTo != nil)
        #expect(bench.trash.trashedOriginals == [cache.id])
        #expect(!exists(item.id) && !exists(cache.id))
    }

    @Test func recycleFailureKeepsLeftovers() async throws {
        let bench = try bench(recycler: FakeRecycler(failure: RecycleBoom()))
        let cache = try leftover(bench, "Caches/\(bundleID)/data")
        let item = try app(bench, "Sample", id: bundleID, leftovers: [cache])
        let report = await executor(bench).clean([item], leftovers: [item.id: [cache]], alsoRemoved: [])
        #expect(report.results[0].error == .recycleFailed("user cancelled"))
        #expect(report.results[0].trashedTo == nil)
        #expect(report.results[0].leftovers == [FileCleanupResult(id: cache.id, title: cache.item.title)])
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(exists(cache.id) && exists(item.id))
        #expect(report.trashedBytes == 0)
    }

    @Test func leftoverAlreadyTrashedByFilesIsSkipped() async throws {
        let bench = try bench()
        let cache = try leftover(bench, "Caches/\(bundleID)/data")
        let dir = AppLeftover(
            item: FileItem(
                id: cache.id.deletingLastPathComponent(), group: .appLeftovers, title: "Caches/\(bundleID)",
                size: 3000, action: .trash, allowedRoot: bench.library),
            preselected: true)
        let item = try app(bench, "Sample", id: bundleID, leftovers: [dir])
        let report = await executor(bench).clean([item], leftovers: [item.id: [dir]], alsoRemoved: [dir.id])
        #expect(report.results[0].leftovers.count == 1)
        #expect(report.results[0].leftovers[0].skippedAsNested)
        #expect(report.results[0].leftovers[0].outcome == nil && report.results[0].leftovers[0].error == nil)
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(report.trashedBytes == 10_000)
    }

    @Test func leftoverInsideTrashedOuterIsSkipped() async throws {
        let bench = try bench()
        let inner = try leftover(bench, "Containers/X/Data/file")
        let outer = canonicalURL(bench.home.path("Library/Containers/X"))!
        let item = try app(bench, "Sample", id: bundleID, leftovers: [inner])
        let report = await executor(bench).clean([item], leftovers: [item.id: [inner]], alsoRemoved: [outer])
        #expect(report.results[0].leftovers[0].skippedAsNested)
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(exists(inner.id))
    }

    @Test func selectedLeftoverInsideSelectedOuterIsSkipped() async throws {
        let bench = try bench()
        let inner = try leftover(bench, "Application Support/Sample/sub/file", size: 500)
        let outerURL = canonicalURL(bench.home.path("Library/Application Support/Sample"))!
        let outer = AppLeftover(
            item: FileItem(
                id: outerURL, group: .appLeftovers, title: "Application Support/Sample", size: 4000, action: .trash,
                allowedRoot: bench.library),
            preselected: true)
        let item = try app(bench, "Sample", id: bundleID, leftovers: [inner, outer])
        let report = await executor(bench).clean(
            [item], leftovers: [item.id: [inner, outer]], alsoRemoved: [])
        #expect(report.results[0].leftovers.map(\.id) == [inner.id, outer.id])
        #expect(report.results[0].leftovers[0].skippedAsNested)
        #expect(report.results[0].leftovers[1].outcome?.trashedTo != nil)
        #expect(bench.trash.trashedOriginals == [outer.id])
        #expect(report.trashedBytes == 10_000 + 4000)
    }

    @Test func oneFailureDoesNotStopOthers() async throws {
        let bench = try bench()
        let first = try app(bench, "Busy", id: "com.example.busy")
        let second = try app(bench, "Sample", id: bundleID)
        let running = [RunningApp(bundleURL: nil, bundleID: "com.example.busy", processID: 7)]
        let report = await executor(bench, running: running).clean([first, second], leftovers: [:], alsoRemoved: [])
        #expect(report.results.map(\.id) == [first.id, second.id])
        #expect(report.results[0].error == .running && report.results[0].trashedTo == nil)
        #expect(report.results[1].error == nil && report.results[1].trashedTo != nil)
        #expect(bench.recycler.calls == [second.id])
    }

    @Test func trashedBytesCountsBundleAndLeftovers() async throws {
        let bench = try bench()
        let one = try leftover(bench, "Caches/\(bundleID)/data", size: 3000)
        let two = try leftover(bench, "Logs/Sample/log", size: 700)
        let item = try app(bench, "Sample", id: bundleID, leftovers: [one, two])
        let report = await executor(bench).clean([item], leftovers: [item.id: [one, two]], alsoRemoved: [])
        #expect(report.trashedBytes == 10_000 + 3000 + 700)
        #expect(report.freeAfter >= 0 && report.freeBefore > 0)
    }

    @Test func strayAndUnselectableLeftoversAreIgnored() async throws {
        let bench = try bench()
        let mine = try leftover(bench, "Caches/\(bundleID)/data")
        var locked = try leftover(bench, "Logs/Sample/log")
        locked.item.selectable = false
        let stray = try leftover(bench, "Caches/com.example.stray/data")
        let item = try app(bench, "Sample", id: bundleID, leftovers: [mine, locked])
        let report = await executor(bench).clean(
            [item], leftovers: [item.id: [mine, locked, stray]], alsoRemoved: [])
        #expect(report.results[0].leftovers.map(\.id) == [mine.id])
        #expect(bench.trash.trashedOriginals == [mine.id])
        #expect(exists(stray.id) && exists(locked.id))
    }

    /// Finder left the bundle in place without an error: the application is reported not moved and its leftovers
    /// are not touched.
    @Test func bundleLeftInPlaceKeepsLeftovers() async throws {
        let bench = try bench(recycler: FakeRecycler(moves: false))
        let cache = try leftover(bench, "Caches/\(bundleID)/data")
        let item = try app(bench, "Sample", id: bundleID, leftovers: [cache])
        let report = await executor(bench).clean([item], leftovers: [item.id: [cache]], alsoRemoved: [])
        #expect(report.results[0].error == .notMoved)
        #expect(report.results[0].trashedTo == nil)
        #expect(report.results[0].leftovers == [FileCleanupResult(id: cache.id, title: cache.item.title)])
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(exists(cache.id) && exists(item.id))
        #expect(report.trashedBytes == 0)
    }

    /// The caller names a leftover by id only: its own copy (here emptying a log under another root) is not what
    /// runs; the scan's item goes to the Trash.
    @Test func callerLeftoverItemIsReplacedByTheScans() async throws {
        let bench = try bench()
        let cache = try leftover(bench, "Caches/\(bundleID)/data")
        let item = try app(bench, "Sample", id: bundleID, leftovers: [cache])
        var forged = cache
        forged.item.action = .truncate
        forged.item.allowedRoot = bench.home.url
        forged.item.title = "forged"
        let report = await executor(bench).clean([item], leftovers: [item.id: [forged]], alsoRemoved: [])
        #expect(report.results[0].leftovers.map(\.title) == [cache.item.title])
        #expect(report.results[0].leftovers[0].outcome?.trashedTo != nil)
        #expect(bench.trash.trashedOriginals == [cache.id])
        #expect(!exists(cache.id))
    }

    /// A leftover of the scan that does not go to the Trash from the Leftovers group is never acted on.
    @Test func scanLeftoverThatIsNotATrashLeftoverIsIgnored() async throws {
        let bench = try bench()
        var log = try leftover(bench, "Logs/Sample/log")
        log.item.action = .truncate
        var cache = try leftover(bench, "Caches/\(bundleID)/data")
        cache.item.group = .appCaches
        let item = try app(bench, "Sample", id: bundleID, leftovers: [log, cache])
        let report = await executor(bench).clean([item], leftovers: [item.id: [log, cache]], alsoRemoved: [])
        #expect(report.results[0].error == nil)
        #expect(report.results[0].leftovers.isEmpty)
        #expect(bench.trash.trashedOriginals.isEmpty)
        #expect(exists(log.id) && exists(cache.id))
    }
}
