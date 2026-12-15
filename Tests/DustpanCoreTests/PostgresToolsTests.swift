import Foundation
import Testing

@testable import DustpanCore

/// Answers `--version` by the tool's path: `…/pg<major>/bin/<name>` → "<name> (PostgreSQL) <major>.1".
private struct VersionRunner: CommandRunning {
    func run(
        _ tool: URL, _ args: [String], cwd: URL?, env: [String: String], unsetting: Set<String>
    ) async throws -> ProcessResult {
        let path = tool.resolvingSymlinksInPath().path(percentEncoded: false)
        guard args == ["--version"], let match = path.firstMatch(of: /pg(\d+)\/bin/) else {
            return ProcessResult(status: 1, stdout: Data(), stderr: Data())
        }
        let out = "\(tool.lastPathComponent) (PostgreSQL) \(match.1).1\n"
        return ProcessResult(status: 0, stdout: Data(out.utf8), stderr: Data())
    }
}

private struct BinDirs {
    let root: URL
    init() throws {
        let base = try #require(realpath(NSTemporaryDirectory(), nil))
        defer { free(base) }
        root = URL(filePath: String(cString: base), directoryHint: .isDirectory)
            .appending(path: "dp-tools-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// Creates `pg<major>/bin/<names>`; `executable: false` leaves out the +x bit.
    @discardableResult
    func make(major: Int, names: [String], executable: Bool = true) throws -> URL {
        let bin = root.appending(path: "pg\(major)/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in names {
            let file = bin.appending(path: name, directoryHint: .notDirectory)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: file.path(percentEncoded: false))
        }
        return bin
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct PostgresToolsTests {
    @Test(arguments: [
        ("pg_dump (PostgreSQL) 17.2", 17),
        ("psql (PostgreSQL) 9.6.24", 9),
        ("pg_dump (PostgreSQL) 18beta1", 18),
    ])
    func parsesMajorVersions(line: String, expected: Int) {
        #expect(parsePostgresMajor(line) == expected)
    }

    @Test func parseRejectsGarbage() {
        #expect(parsePostgresMajor("garbage") == nil)
    }

    @Test func picksOldestDumpNotOlderThanServer() async throws {
        let dirs = try BinDirs()
        defer { dirs.remove() }
        let searched = try [14, 16, 18].map { try dirs.make(major: $0, names: ["pg_dump"]) }
        let tools = PostgresTools(searchDirectories: searched, runner: VersionRunner())
        #expect(await tools.pgDump(forServerMajor: 15)?.major == 16)
        #expect(await tools.pgDump(forServerMajor: 18)?.major == 18)
        #expect(await tools.pgDump(forServerMajor: 19) == nil)
    }

    @Test func psqlIsNewest() async throws {
        let dirs = try BinDirs()
        defer { dirs.remove() }
        let searched = try [14, 17].map { try dirs.make(major: $0, names: ["psql"]) }
        let tools = PostgresTools(searchDirectories: searched, runner: VersionRunner())
        #expect(await tools.psql()?.major == 17)
    }

    @Test func skipsMissingAndNonExecutable() async throws {
        let dirs = try BinDirs()
        defer { dirs.remove() }
        let empty = try dirs.make(major: 14, names: [])
        let noExec = try dirs.make(major: 15, names: ["psql"], executable: false)
        let absent = dirs.root.appending(path: "nope/bin", directoryHint: .isDirectory)
        let tools = PostgresTools(searchDirectories: [empty, noExec, absent], runner: VersionRunner())
        #expect(await tools.all("psql").isEmpty)
        #expect(await tools.psql() == nil)
    }

    @Test func sameRealpathCountsOnce() async throws {
        let dirs = try BinDirs()
        defer { dirs.remove() }
        let real = try dirs.make(major: 16, names: ["psql"])
        let link = dirs.root.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: link.appending(path: "psql", directoryHint: .notDirectory),
            withDestinationURL: real.appending(path: "psql", directoryHint: .notDirectory))
        let tools = PostgresTools(searchDirectories: [real, link], runner: VersionRunner())
        #expect(await tools.all("psql").count == 1)
    }

    @Test func skipsBinaryWhoseVersionCannotBeRead() async throws {
        let dirs = try BinDirs()
        defer { dirs.remove() }
        // A path without `pg<major>/bin` makes VersionRunner exit non-zero.
        let odd = dirs.root.appending(path: "odd", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        let file = odd.appending(path: "psql", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false))
        let tools = PostgresTools(searchDirectories: [odd], runner: VersionRunner())
        #expect(await tools.all("psql").isEmpty)
    }

    @Test func serverOrdersByPortThenPath() {
        let a = PostgresServer(socketDirectory: URL(filePath: "/tmp/b"), port: 5432)
        let b = PostgresServer(socketDirectory: URL(filePath: "/tmp/a"), port: 5433)
        let c = PostgresServer(socketDirectory: URL(filePath: "/tmp/a"), port: 5432)
        #expect([b, a, c].sorted() == [c, a, b])
    }

    @Test(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
    func clusterStarts() async throws {
        let first = try await PostgresCluster.shared.server()
        let second = try await PostgresCluster.shared.server()
        #expect(first == second)
        let name = "t_probe_\(UUID().uuidString.prefix(8).lowercased())"
        try await PostgresCluster.shared.createDatabase(name)
        #expect(try await PostgresCluster.shared.exists(name))
        #expect(try await PostgresCluster.shared.exists("t_absent_\(name)") == false)
    }

    @Test(.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required))
    func clusterHoldsConnectionAndRunsPasswordServer() async throws {
        let name = "t_hold_\(UUID().uuidString.prefix(8).lowercased())"
        try await PostgresCluster.shared.createDatabase(name)
        let held = try await PostgresCluster.shared.holdConnection(to: name)
        #expect(held.isRunning)
        held.terminate()
        // Not `waitUntilExit()`: on a test's task thread it can wait forever for a termination it already missed.
        for _ in 0..<200 where held.isRunning { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!held.isRunning)

        let main = try await PostgresCluster.shared.server()
        try await PostgresCluster.shared.withPasswordServer { server, password in
            #expect(server != main)
            #expect(!password.isEmpty)
            #expect(FileManager.default.fileExists(atPath: server.socketDirectory.path(percentEncoded: false)))
        }
    }
}
