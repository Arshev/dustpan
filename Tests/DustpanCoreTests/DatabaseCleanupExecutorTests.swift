import Foundation
import Testing

@testable import DustpanCore

@Suite(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
struct DatabaseCleanupExecutorTests {
    let cluster = PostgresCluster.shared

    private func executor(
        _ bench: DatabaseBench, remover: DatabaseRemover? = nil,
        inventory: @escaping @Sendable () async -> RepoInventoryResult
    ) -> DatabaseCleanupExecutor {
        DatabaseCleanupExecutor(
            remover: remover ?? bench.remover(), client: bench.client,
            discovery: PostgresServerDiscovery(socketDirectories: [bench.server.socketDirectory]),
            inventory: inventory, freeSpaceAt: bench.fixture.root)
    }

    @Test func executorContinuesAfterFailure() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let (busy, free) = (bench.id + "_test_ft998", bench.id + "_test_ft999")
        try await cluster.createDatabase(busy)
        try await cluster.createDatabase(free)
        let inventory = try await bench.inventory()
        let items = [
            try await bench.scanItem(busy, inventory: inventory), try await bench.scanItem(free, inventory: inventory),
        ]
        let held = try await cluster.holdConnection(to: busy)
        defer { held.terminate() }

        let report = await executor(bench, inventory: { inventory }).clean(items)

        try #require(report.results.map(\.name) == [busy, free])
        #expect(report.results.map(\.id) == items.map(\.id))
        #expect(report.results[0].error == .inUse && report.results[0].outcome == nil)
        #expect(report.results[1].error == nil && report.results[1].outcome == DatabaseRemovalOutcome())
        #expect(try await cluster.exists(busy))
        #expect(try await !cluster.exists(free))
        #expect(report.freeBefore > 0 && report.freeAfter > 0)
        #expect(report.freedBytes == max(0, report.freeAfter - report.freeBefore))
        #expect(report.dumpsTrashedBytes == 0)
    }

    @Test func executorReportsDumpBytes() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let names = [bench.id + "_dev_ft998", bench.id + "_dev_ft999", bench.id + "_test_ft997"]
        for name in names { try await cluster.createDatabase(name) }
        let inventory = try await bench.inventory()
        var items: [DatabaseItem] = []
        for name in names { items.append(try await bench.scanItem(name, inventory: inventory)) }

        let report = await executor(bench, inventory: { inventory }).clean(items)

        #expect(report.results.allSatisfy { $0.error == nil })
        let bytes = report.results.compactMap(\.outcome).map(\.dumpBytes)
        #expect(bytes.count == 3 && bytes[0] > 0 && bytes[1] > 0 && bytes[2] == 0)
        #expect(report.dumpsTrashedBytes == bytes.reduce(0, +))
        #expect(bench.trash.trashedOriginals.count == 2)
        for name in names { #expect(try await !cluster.exists(name)) }
    }

    /// The executor reads the trees again: a branch made after the scan stops the drop.
    @Test func executorReadsTheInventoryAgain() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        let item = try await bench.scanItem(name, inventory: try await bench.inventory())
        try #require(item.status == .orphan)
        try bench.fixture.git(["branch", "ft-999"], in: bench.fixture.repo)
        let fixture = bench.fixture

        let report = await executor(bench) {
            await RepoInventoryReader(tools: ToolLocator(), runner: ProcessRunner()).read(roots: [fixture.root])
        }.clean([item])

        #expect(report.results.map(\.error) == [.changedSinceConfirmation])
        #expect(try await cluster.exists(name))
    }

    /// Ruling R12: when the trees and branches cannot all be read again, no database is dropped or dumped.
    @Test(arguments: ["gitMissing", "failedRepository"])
    func incompleteFreshInventoryRefusesEverything(_ cause: String) async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let names = [bench.id + "_test_ft999", bench.id + "_dev_ft998"]
        for name in names { try await cluster.createDatabase(name) }
        let inventory = try await bench.inventory()
        var items: [DatabaseItem] = []
        for name in names { items.append(try await bench.scanItem(name, inventory: inventory)) }
        try #require(items[0].status == .orphan)

        let fresh: RepoInventoryResult
        if cause == "gitMissing" {
            // What `RepoInventoryReader` returns without git: no repositories at all.
            fresh = RepoInventoryResult(gitMissing: true)
        } else {
            // A repository git cannot read: its trees and branches are left out.
            try Data("garbage\n".utf8).write(
                to: bench.fixture.commonGitDir.appending(path: "HEAD", directoryHint: .notDirectory))
            fresh = await RepoInventoryReader(tools: ToolLocator(), runner: ProcessRunner())
                .read(roots: [bench.fixture.root])
            // The bare `remote.git` next to it still reads; the clone with the trees does not.
            try #require(fresh.failedRepos.map(\.lastPathComponent) == [".git"] && !fresh.isComplete, "\(fresh)")
        }
        let incomplete = fresh

        let report = await executor(bench, inventory: { incomplete }).clean(items)

        // Ruling R17: the refusal names the cause the executor found in its own fresh inventory.
        #expect(report.results.map(\.error) == [.ownersNotVerified(fresh.gaps), .ownersNotVerified(fresh.gaps)])
        #expect(
            fresh.gaps
                == (cause == "gitMissing"
                    ? InventoryGaps(gitMissing: true)
                    : InventoryGaps(failedRepos: [canonicalURL(bench.fixture.commonGitDir) ?? bench.fixture.commonGitDir])))
        #expect(report.results.allSatisfy { $0.outcome == nil })
        #expect(report.dumpsTrashedBytes == 0)
        #expect(bench.dumpFiles().isEmpty && bench.trash.trashedOriginals.isEmpty)
        for name in names { #expect(try await cluster.exists(name)) }
    }

    /// The dump went to the Trash, then the database was found in use: the result says both, and the dump's bytes
    /// count.
    @Test func dumpOfFailedDropCountsAsTrashed() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        let runner = AfterDumpRunner.holdingConnection()
        defer { runner.release() }

        let report = await executor(
            bench, remover: bench.remover(dumper: PostgresDumper(runner: runner)), inventory: { inventory }
        ).clean([item])

        try #require(report.results.map(\.error) == [.inUse])
        let outcome = try #require(report.results[0].outcome)
        #expect(outcome.dumpTrashedTo != nil && outcome.dumpBytes > 0)
        #expect(report.dumpsTrashedBytes == outcome.dumpBytes)
        #expect(try await cluster.exists(name))
    }
}
