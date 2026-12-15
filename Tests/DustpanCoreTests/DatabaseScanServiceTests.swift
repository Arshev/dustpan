import Foundation
import Testing

@testable import DustpanCore

/// Runs psql for real, but only against a test cluster (`/private/tmp/dp-pg-…`) or the dead socket a test makes
/// (`/private/tmp/dp-sock-…`), through exactly one `--dbname`. A broken conninfo would otherwise fall back to the
/// default socket in `/tmp`, where the user's own servers listen.
private struct ScanTestRunner: CommandRunning {
    private let inner = ProcessRunner()
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>)
        async throws -> ProcessResult
    {
        let targets = args.filter { $0.hasPrefix("--dbname=") }
        guard targets.count == 1,
            targets[0].hasPrefix("--dbname=host='/private/tmp/dp-pg-")
                || targets[0].hasPrefix("--dbname=host='/private/tmp/dp-sock-")
        else { throw NotATestClusterError(args: args) }
        return try await inner.run(
            tool, args, cwd: cwd, env: PostgresTestEnvironment.safeDefaults.merging(env) { _, new in new },
            unsetting: unsetting.union(PostgresTestEnvironment.scrubbed()))
    }
}

/// A short temp directory holding one unix socket that is bound but never listens: a connection is refused.
private struct DeadSocketDir {
    let real: URL

    init(port: Int) throws {
        var template = Array("/tmp/dp-sock-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }
        let path = String(cString: try #require(made))
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        real = URL(filePath: String(cString: resolved), directoryHint: .isDirectory)

        let socketPath = path + "/.s.PGSQL.\(port)"
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0, "bind \(socketPath): errno \(errno)")
    }

    func remove() { try? FileManager.default.removeItem(at: real) }
}

private func service(
    discovery: [URL], inventory: @escaping @Sendable () async -> RepoInventoryResult
) -> DatabaseScanService {
    DatabaseScanService(
        discovery: PostgresServerDiscovery(socketDirectories: discovery),
        tools: PostgresTools(runner: ProcessRunner()), runner: ScanTestRunner(), inventory: inventory)
}

@Suite struct DatabaseScanServiceNoClusterTests {
    @Test func missingPsql() async {
        let empty = FileManager.default.temporaryDirectory
            .appending(path: "dp-empty-\(UUID().uuidString)", directoryHint: .isDirectory)
        let scan = DatabaseScanService(
            discovery: PostgresServerDiscovery(socketDirectories: [empty]),
            tools: PostgresTools(searchDirectories: [], runner: ProcessRunner()), runner: ScanTestRunner(),
            inventory: { RepoInventoryResult() })

        let report = await scan.scan()

        #expect(report.missingTool == "psql")
        #expect(!report.inventoryComplete)
        #expect(report.items.isEmpty)
        #expect(report.servers.isEmpty)
    }
}

@Suite(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
struct DatabaseScanServiceTests {
    let cluster = PostgresCluster.shared

    /// A repo with a tree on branch `ft-111`, read the way the app reads it.
    private func inventory(_ fixture: GitFixture) async throws -> RepoInventoryResult {
        _ = try fixture.addWorktree(branch: "ft-111")
        let result = await RepoInventoryReader(tools: ToolLocator(), runner: ProcessRunner())
            .read(roots: [fixture.root])
        try #require(result.isComplete)
        return result
    }

    @Test func orphanIsPreselectedLinkedIsNot() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let inventory = try await inventory(fixture)
        let server = try await cluster.server()
        let id = "t" + syntheticID()
        for suffix in ["_test_ft111", "_test_ft999", "_test"] { try await cluster.createDatabase(id + suffix) }

        let report = await service(discovery: [server.socketDirectory], inventory: { inventory }).scan()

        #expect(report.missingTool == nil)
        #expect(report.inventoryComplete && report.inventoryGaps == InventoryGaps())
        guard case .ok(let major) = report.servers[server] else {
            Issue.record("server state \(String(describing: report.servers[server]))")
            return
        }
        let mine = report.items.filter { $0.name.hasPrefix(id) }
        #expect(mine.map(\.name) == [id + "_test", id + "_test_ft111", id + "_test_ft999"])
        let byName = Dictionary(uniqueKeysWithValues: mine.map { ($0.name, $0) })
        let base = try #require(byName[id + "_test"])
        let linked = try #require(byName[id + "_test_ft111"])
        let orphan = try #require(byName[id + "_test_ft999"])
        #expect(base.status == .projectBase && !base.verdict.selectable && !base.verdict.preselected)
        guard case .linked(let owners) = linked.status else {
            Issue.record("status \(linked.status)")
            return
        }
        #expect(owners.map(\.branch) == ["ft-111"])
        #expect(linked.verdict.selectable && !linked.verdict.preselected)
        #expect(orphan.status == .orphan)
        #expect(orphan.verdict.selectable && orphan.verdict.preselected)
        #expect(orphan.serverMajor == major && orphan.size == (orphan.row.size ?? 0) && orphan.size > 0)
        #expect(orphan.id == DatabaseItem.ID(server: server, oid: orphan.row.oid))
        #expect(report.items.allSatisfy { $0.status != .system })
        #expect(!report.items.contains { $0.name == "postgres" || $0.name.hasPrefix("template") })
    }

    @Test func incompleteInventoryPreselectsNothing() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        var inventory = try await inventory(fixture)
        inventory.failedRepos = [fixture.commonGitDir]
        let incomplete = inventory
        let server = try await cluster.server()
        let id = "t" + syntheticID()
        for suffix in ["_test_ft111", "_test_ft999", "_test"] { try await cluster.createDatabase(id + suffix) }

        let report = await service(discovery: [server.socketDirectory], inventory: { incomplete }).scan()

        #expect(!report.inventoryComplete)
        #expect(report.inventoryGaps == InventoryGaps(failedRepos: [fixture.commonGitDir]))
        let mine = report.items.filter { $0.name.hasPrefix(id) }
        #expect(mine.count == 3)
        #expect(mine.allSatisfy { !$0.verdict.preselected })
        #expect(mine.first { $0.name.hasSuffix("ft999") }?.status == .unlinked)
    }

    /// Ruling R14: while the owners cannot all be read, no database can be selected, not even a linked one (a
    /// removal would be refused anyway, ruling R12). The badges stay.
    @Test func incompleteInventoryMakesNothingSelectable() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        var inventory = try await inventory(fixture)
        inventory.gitMissing = false
        inventory.unreadablePaths = [fixture.root.appending(path: "locked", directoryHint: .isDirectory)]
        let incomplete = inventory
        let server = try await cluster.server()
        let id = "t" + syntheticID()
        for suffix in ["_test_ft111", "_test_ft999", "_dev_ft999"] { try await cluster.createDatabase(id + suffix) }

        let report = await service(discovery: [server.socketDirectory], inventory: { incomplete }).scan()

        #expect(!report.inventoryComplete)
        #expect(report.inventoryGaps == InventoryGaps(unreadablePaths: incomplete.unreadablePaths))
        let mine = report.items.filter { $0.name.hasPrefix(id) }
        #expect(mine.count == 3)
        #expect(mine.allSatisfy { !$0.verdict.selectable && !$0.verdict.preselected })
        let linked = try #require(mine.first { $0.name.hasSuffix("_test_ft111") })
        guard case .linked = linked.status else {
            Issue.record("status \(linked.status)")
            return
        }
        #expect(linked.verdict.badges.contains(.linked))
        #expect(try #require(mine.first { $0.name.hasSuffix("_dev_ft999") }).verdict.badges.contains(.dumpFirst))
    }

    @Test func oneServerFailingKeepsOthers() async throws {
        let server = try await cluster.server()
        let dead = try DeadSocketDir(port: server.port == 54999 ? 54998 : 54999)
        defer { dead.remove() }
        let id = "t" + syntheticID()
        try await cluster.createDatabase(id + "_test")

        let report = await service(
            discovery: [server.socketDirectory, dead.real], inventory: { RepoInventoryResult() }
        ).scan()

        #expect(report.servers.count == 2)
        guard case .ok = report.servers[server] else {
            Issue.record("server state \(String(describing: report.servers[server]))")
            return
        }
        let deadServer = try #require(report.servers.keys.first { $0 != server })
        guard case .failed(let message) = report.servers[deadServer] else {
            Issue.record("state \(String(describing: report.servers[deadServer]))")
            return
        }
        #expect(!message.isEmpty && !message.contains("\n"))
        #expect(report.items.contains { $0.name == id + "_test" && $0.id.server == server })
        #expect(report.items.allSatisfy { $0.id.server == server })
    }

    @Test func passwordServer() async throws {
        try await cluster.withPasswordServer { server, _ in
            let report = await service(discovery: [server.socketDirectory], inventory: { RepoInventoryResult() })
                .scan()

            #expect(report.servers == [server: .needsPassword])
            #expect(report.items.isEmpty)
        }
    }
}
