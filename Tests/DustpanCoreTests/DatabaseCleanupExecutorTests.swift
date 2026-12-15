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

    /// An incomplete fresh inventory makes no orphans, but a database the user confirmed is still dropped: only a
    /// new owner or a project base stops it.
    @Test func incompleteFreshInventoryStillDropsConfirmed() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_test_ft999"
        try await cluster.createDatabase(name)
        var inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        try #require(item.status == .orphan)
        inventory.gitMissing = true
        let incomplete = inventory

        let report = await executor(bench, inventory: { incomplete }).clean([item])

        #expect(report.results.map(\.error) == [nil])
        #expect(try await !cluster.exists(name))
    }

    /// The dump went to the Trash, then the `DROP` failed: the result says both, and the dump's bytes count.
    @Test func dumpOfFailedDropCountsAsTrashed() async throws {
        let bench = try await DatabaseBench()
        defer { bench.cleanup() }
        let name = bench.id + "_dev_ft999"
        try await cluster.createDatabase(name)
        let inventory = try await bench.inventory()
        let item = try await bench.scanItem(name, inventory: inventory)
        let runner = HoldAfterDumpRunner()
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
