import Foundation
import Testing

@testable import DustpanCore

/// Returns a fixed snapshot and counts how often it was taken.
private final class CountingUsage: UsageSnapshotting, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let value: UsageSnapshot
    init(_ value: UsageSnapshot = UsageSnapshot(paths: [])) { self.value = value }
    var calls: Int { lock.withLock { count } }
    func snapshot() async -> UsageSnapshot {
        lock.withLock { count += 1 }
        return value
    }
}

struct FileCleanupExecutorTests {
    private let udid = "AAAAAAAA-1111-2222-3333-444444444444"

    private func executor(
        _ bench: RemoverBench, usage: CountingUsage = CountingUsage(), simctl: FakeSimctlDelete = FakeSimctlDelete(),
        trash: Trashing? = nil
    ) -> FileCleanupExecutor {
        FileCleanupExecutor(
            remover: bench.remover(simctl: simctl, trash: trash), usage: usage, freeSpaceAt: bench.home.url)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    @Test func nestedInsideSelectedSkipped() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/node_modules/.cache/x", size: 1000)
        try bench.home.make("proj/node_modules/pkg/index.js", size: 2000)
        let inner = bench.item("proj/node_modules/.cache", size: 1000)
        let outer = bench.item("proj/node_modules", size: 5000)
        let usage = CountingUsage()
        let report = await executor(bench, usage: usage).clean([inner, outer], alsoRemoved: [])
        #expect(report.results.map(\.id) == [inner.id, outer.id])
        #expect(report.results[0].skippedAsNested && report.results[0].error == nil && report.results[0].outcome == nil)
        #expect(!report.results[1].skippedAsNested && report.results[1].outcome?.trashedTo != nil)
        #expect(bench.trash.trashedOriginals == [outer.id])
        #expect(report.trashedBytes == 5000)
        #expect(usage.calls == 1)
    }

    /// R5: the outer item is tried first; when it fails, the inner one runs with its own checks.
    @Test func innerCleanedWhenOuterFails() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/node_modules/.cache/x", size: 1000)
        let open = try bench.home.make("proj/node_modules/pkg/index.js")
        let inner = bench.item("proj/node_modules/.cache", size: 1000)
        let outer = bench.item("proj/node_modules", size: 5000)
        let usage = CountingUsage(UsageSnapshot(paths: [open.path(percentEncoded: false)]))
        let report = await executor(bench, usage: usage).clean([inner, outer], alsoRemoved: [])
        #expect(report.results.map(\.id) == [inner.id, outer.id])
        #expect(!report.results[0].skippedAsNested && report.results[0].outcome?.trashedTo != nil)
        #expect(report.results[1].error == .inUse)
        #expect(bench.trash.trashedOriginals == [inner.id])
        #expect(report.trashedBytes == 1000)
        #expect(exists(open))
    }

    @Test func innerStillSkippedInsideRemovedTreeWhenOuterFails() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/node_modules/.cache/x")
        let report = await executor(bench).clean(
            [bench.item("proj/node_modules/.cache"), bench.item("proj/node_modules", selectable: false)],
            alsoRemoved: [bench.root])
        #expect(report.results.map(\.skippedAsNested) == [true, true])
        #expect(bench.trash.trashedOriginals.isEmpty)
    }

    @Test func samePathTwiceRemovedOnce() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/coverage/x")
        let item = bench.item("proj/coverage", size: 700)
        let report = await executor(bench).clean([item, item], alsoRemoved: [])
        #expect(report.results.map(\.skippedAsNested) == [false, true])
        #expect(report.results.allSatisfy { $0.error == nil })
        #expect(report.trashedBytes == 700)
    }

    @Test func siblingWithSharedPrefixIsNotNested() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/tmp/x")
        try bench.home.make("proj/tmp-cache/x")
        let report = await executor(bench).clean(
            [bench.item("proj/tmp"), bench.item("proj/tmp-cache")], alsoRemoved: [bench.home.path("proj/tm")])
        #expect(report.results.allSatisfy { !$0.skippedAsNested && $0.outcome != nil })
    }

    @Test func insideRemovedWorktreeSkipped() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/node_modules/x")
        try bench.home.make("other/coverage/x", size: 300)
        let inside = bench.item("proj/node_modules")
        let elsewhere = FileItem(
            id: bench.home.path("other/coverage"), group: .projectJunk, title: "coverage", size: 300, action: .trash,
            allowedRoot: bench.home.path("other"))
        let report = await executor(bench).clean([inside, elsewhere], alsoRemoved: [bench.root])
        #expect(report.results.map(\.skippedAsNested) == [true, false])
        #expect(exists(inside.id))
        #expect(bench.trash.trashedOriginals == [elsewhere.id])
        #expect(report.trashedBytes == 300)
    }

    @Test func failureDoesNotStopOthers() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/a/x")
        try bench.home.make("proj/c/x")
        let used = try bench.home.make("proj/d/open.txt")
        let usage = CountingUsage(UsageSnapshot(paths: [used.path(percentEncoded: false)]))
        let items = [bench.item("proj/a"), bench.item("proj/b-gone"), bench.item("proj/d"), bench.item("proj/c")]
        let report = await executor(bench, usage: usage).clean(items, alsoRemoved: [])
        #expect(report.results.map(\.id) == items.map(\.id))
        #expect(report.results.map(\.error) == [nil, .gone, .inUse, nil])
        #expect(report.results.map(\.title) == ["proj/a", "proj/b-gone", "proj/d", "proj/c"])
        #expect(bench.trash.trashedOriginals == [items[0].id, items[3].id])
        #expect(usage.calls == 1)
    }

    @Test func trashedBytesCountsOnlyTrash() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/cache/x")
        try bench.home.make("proj/log/big.log", size: 20_000)
        try bench.home.make("proj/\(udid)/data/file.bin")
        let simData = bench.home.path("proj/\(udid)/data")
        let items = [
            bench.item("proj/cache", size: 111),
            bench.item("proj/log/big.log", action: .truncate, size: 20_000),
            bench.item("proj/\(udid)/data", action: .simctlDelete(udid: udid), size: 9999),
        ]
        let report = await executor(bench, simctl: FakeSimctlDelete(removes: simData)).clean(items, alsoRemoved: [])
        #expect(report.results.allSatisfy { $0.error == nil && $0.outcome != nil })
        #expect(report.results[1].outcome?.freedByTruncate == 20_000)
        #expect(report.trashedBytes == 111)
    }

    @Test func failedTrashIsNotCounted() async throws {
        let bench = try RemoverBench()
        try bench.home.make("proj/a/x")
        try bench.home.make("proj/b/x")
        let failing = try TestTrash(failure: POSIXError(.EPERM), succeedFirst: 1)
        defer { failing.cleanup() }
        let report = await executor(bench, trash: failing)
            .clean([bench.item("proj/a", size: 10), bench.item("proj/b", size: 20)], alsoRemoved: [])
        #expect(report.results[0].error == nil)
        guard case .trashFailed = report.results[1].error else {
            Issue.record("expected trashFailed")
            return
        }
        #expect(report.trashedBytes == 10)
    }

    @Test func freeSpaceMeasuredBothSides() async throws {
        let bench = try RemoverBench()
        let report = await executor(bench).clean([], alsoRemoved: [])
        #expect(report.freeBefore > 0 && report.freeAfter > 0 && report.results.isEmpty)
    }

    @Test func unmeasurableFreeSpaceCountsAsUnchanged() async throws {
        let bench = try RemoverBench()
        let executor = FileCleanupExecutor(
            remover: bench.remover(), usage: CountingUsage(), freeSpaceAt: bench.home.path("no/such/volume"))
        let report = await executor.clean([], alsoRemoved: [])
        #expect(report.freeBefore == 0 && report.freeAfter == 0 && report.freedBytes == 0)
    }

    @Test func withoutNestedKeepsOutermost() {
        let paths = ["/a/b", "/a/b/c", "/a/bc", "/a/b", "/x/y/z", "/x/y", "/a/b/"].map { URL(filePath: $0) }
        #expect(withoutNested(paths).map { $0.path(percentEncoded: false) } == ["/a/b", "/a/bc", "/x/y"])
    }
}
