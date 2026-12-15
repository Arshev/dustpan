import Foundation
import Testing
@testable import DustpanCore

@Suite struct ToolLocatorTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func findsGit() {
        #expect(ToolLocator().find("git") != nil)
    }

    /// lsof lives in /usr/sbin, which a GUI app's search list must include.
    @Test func findsLsof() {
        #expect(ToolLocator().find("lsof") == URL(filePath: "/usr/sbin/lsof", directoryHint: .notDirectory))
    }

    @Test func missingToolIsNil() {
        #expect(ToolLocator().find("dustpan-no-such-tool") == nil)
    }

    @Test func findsExecutableInCustomPath() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let tool = tmp.appending(path: "fake-tool")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        #expect(ToolLocator(searchPaths: [tmp]).find("fake-tool") == tool)
    }

    @Test func nonExecutableFileIsNotFound() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let tool = tmp.appending(path: "fake-tool")
        try Data("x".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tool.path)
        #expect(ToolLocator(searchPaths: [tmp]).find("fake-tool") == nil)
    }
}
