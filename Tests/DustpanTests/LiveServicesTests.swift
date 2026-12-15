import Foundation
import Testing

@testable import Dustpan
@testable import DustpanCore

/// The production wiring, on an empty temp folder only: no project is scanned and nothing is removed.
@Suite struct LiveServicesTests {
    private static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(
            path: "dustpan-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let noTools = ToolLocator(
        searchPaths: [URL(filePath: "/nonexistent/dustpan-no-tools", directoryHint: .isDirectory)])

    @Test func scannerWithoutGitReportsTheMissingTool() async {
        let report = await LiveWorktreeScanner(tools: Self.noTools).scan(roots: [URL(filePath: "/nonexistent")])
        #expect(report.missingTool == "git")
        #expect(report.items.isEmpty)
    }

    /// Hermetic: the only tool on the search path is a stub named `git`, needed only to get past the "git missing"
    /// check; with no repository under the root no git command runs (the stub would exit 97 if it did). No lsof means
    /// the usage probe fails closed, and no gh means no pull request lookup, whatever this Mac has installed. The
    /// "check pull requests" setting is still read from the defaults, so either PR status is accepted.
    @Test func scannerFindsNothingInAnEmptyFolder() async throws {
        let dir = try Self.tempDir()
        let bin = try Self.tempDir()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: bin)
        }
        let stub = bin.appending(path: "git")
        try Data("#!/bin/sh\nexit 97\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path(percentEncoded: false))

        let report = await LiveWorktreeScanner(tools: ToolLocator(searchPaths: [bin])).scan(roots: [dir])
        #expect(report.missingTool == nil)
        #expect(report.items.isEmpty)
        #expect(report.skipped.isEmpty)
        #expect(report.usageCheckFailed, "lsof is not on the search path: the probe must fail closed")
        #expect(report.prCheck == .disabled || report.prCheck == .ghMissing)
    }

    @Test func cleanerWithoutGitFailsEveryItemAndKeepsFreeSpace() async {
        let items = [Fixture.merged, Fixture.unknown]
        let report = await LiveWorktreeCleaner(home: URL(filePath: "/nonexistent"), tools: Self.noTools)
            .clean(items, confirmed: [Fixture.unknown.id], freeBytes: 4_242)
        #expect(report.results == items.map { CleanupResult(id: $0.id, error: .gitNotFound) })
        #expect(report.freeBefore == 4_242 && report.freeAfter == 4_242 && report.trashedBytes == 0)
    }

    @Test func cleanerWithNothingChosenRemovesNothing() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = await LiveWorktreeCleaner(home: dir).clean([], confirmed: [], freeBytes: 0)
        #expect(report.results.isEmpty)
        #expect(report.trashedBytes == 0)
    }
}
