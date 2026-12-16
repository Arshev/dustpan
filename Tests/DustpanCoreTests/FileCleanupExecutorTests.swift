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
        // Not a project group: R8 would refuse every item of a checkout in use, the inner one too.
        let inner = bench.item("proj/node_modules/.cache", size: 1000, group: .packageCaches)
        let outer = bench.item("proj/node_modules", size: 5000, group: .packageCaches)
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
        // Not a project group: R8 would refuse every item of a checkout in use.
        let items = ["proj/a", "proj/b-gone", "proj/d", "proj/c"].map { bench.item($0, group: .packageCaches) }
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

    // MARK: Outermost paths in O(n log n)

    /// The former pairwise rule: a path is dropped when it lies strictly inside another one, or repeats an earlier one.
    private static func referenceOutermost(_ paths: [URL]) -> [Int] {
        let normalized = paths.map { normalizedPath($0.path(percentEncoded: false)) }
        return normalized.indices.filter { index in
            !normalized.indices.contains { other in
                other != index
                    && (isStrictlyInside(normalized[index], normalized[other])
                        || (other < index && normalized[other] == normalized[index]))
            }
        }
    }

    /// Random trees of short names, so siblings with shared prefixes ("a", "ab"), repeats, trailing slashes and deep
    /// nesting all occur.
    private static func randomPaths(count: Int, using rng: inout some RandomNumberGenerator) -> [URL] {
        let names = ["a", "ab", "b", "a b", "ä", "node_modules", ".cache"]
        return (0..<count).map { _ in
            let depth = Int.random(in: 1...5, using: &rng)
            let path = "/" + (0..<depth).map { _ in names.randomElement(using: &rng)! }.joined(separator: "/")
            return URL(filePath: Bool.random(using: &rng) ? path + "/" : path)
        }
    }

    @Test func outermostMatchesThePairwiseRuleOnRandomPaths() {
        var rng = SplitMix64(seed: 0xD057_9A11)
        for round in 0..<200 {
            let paths = Self.randomPaths(count: Int.random(in: 0...40, using: &rng), using: &rng)
            let expected = Self.referenceOutermost(paths)
            let normalized = paths.map { normalizedPath($0.path(percentEncoded: false)) }
            #expect(withoutNested(paths) == expected.map { normalized[$0] }, "round \(round): \(paths)")
            let sized = paths.enumerated().map { ($0.element, Int64($0.offset + 1) * 7) }
            #expect(
                outermostTotal(sized) == expected.reduce(0) { $0 + sized[$1].1 }, "round \(round): \(paths)")
        }
    }

    @Test func outermostTotalCountsNestedAndRepeatedOnce() {
        let sized: [(URL, Int64)] = [
            (URL(filePath: "/w/tree"), 100), (URL(filePath: "/w/tree/node_modules"), 40),
            (URL(filePath: "/w/tree-2/coverage"), 5), (URL(filePath: "/w/tree/"), 999), (URL(filePath: "/x"), 1),
        ]
        #expect(outermostTotal(sized) == 106, "the first of a repeated path counts, the folder inside does not")
        #expect(outermostTotal([]) == 0)
    }

    /// Totals are recomputed on every click: 2000 nested paths must stay far below a frame budget. The bound is
    /// generous for debug builds and slow CI; the pairwise rule took seconds here.
    @Test func outermostOfTwoThousandPathsIsFast() {
        var rng = SplitMix64(seed: 42)
        var sized: [(URL, Int64)] = []
        for repo in 0..<200 {
            let root = "/Users/someone/dev/repo-\(repo)"
            sized.append((URL(filePath: root), 10))
            for inner in 0..<9 {
                let depth = Int.random(in: 1...4, using: &rng)
                let tail = (0..<depth).map { "d\($0)-\(inner)" }.joined(separator: "/")
                sized.append((URL(filePath: "\(root)/\(tail)"), 1))
            }
        }
        #expect(sized.count == 2000)
        let clock = ContinuousClock()
        var total: Int64 = 0
        let elapsed = clock.measure { total = outermostTotal(sized) }
        #expect(total == 2000, "only the 200 repository roots count")
        #expect(elapsed < .milliseconds(200), "2000 paths took \(elapsed)")
    }
}

/// A small seeded generator: the random cases are the same on every run.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
