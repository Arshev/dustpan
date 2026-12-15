import Foundation
import Testing

@testable import DustpanCore

struct SizeCalculatorTests {
    private let fiveMB = 5 * 1024 * 1024

    private func makeTemp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-size-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeFile(_ url: URL, bytes: Int) throws {
        try Data(repeating: 0xAB, count: bytes).write(to: url)
    }

    @Test func symlinkTargetNotCounted() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let outside = tmp.appending(path: "outside.bin")
        try writeFile(outside, bytes: fiveMB)
        let dir = tmp.appending(path: "dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appending(path: "link"), withDestinationURL: outside)

        let size = try SizeCalculator().allocatedSize(of: dir)
        #expect(size < 64 * 1024)
    }

    @Test func symlinkToDirectoryNotFollowed() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let outside = tmp.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try writeFile(outside.appending(path: "big.bin"), bytes: fiveMB)
        let dir = tmp.appending(path: "dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appending(path: "link"), withDestinationURL: outside)

        #expect(try SizeCalculator().allocatedSize(of: dir) < 64 * 1024)
    }

    @Test func hardlinkCountedOnce() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appending(path: "dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let original = dir.appending(path: "a.bin")
        try writeFile(original, bytes: fiveMB)
        try FileManager.default.linkItem(at: original, to: dir.appending(path: "b.bin"))

        let size = try SizeCalculator().allocatedSize(of: dir)
        #expect(size >= Int64(fiveMB))
        #expect(size <= Int64(fiveMB + 64 * 1024))
    }

    @Test func sparseFileCountedByBlocks() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appending(path: "sparse.bin")
        #expect(FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 100 * 1024 * 1024)
        try handle.close()

        let size = try SizeCalculator().allocatedSize(of: tmp)
        #expect(size < 1024 * 1024)
    }

    @Test func missingRootThrows() {
        let missing = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-missing-\(UUID().uuidString)")
        #expect(throws: (any Error).self) { try SizeCalculator().allocatedSize(of: missing) }
    }

    @Test func unreadableSubdirectoryIsSkipped() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try writeFile(tmp.appending(path: "ok.bin"), bytes: 100_000)
        let locked = tmp.appending(path: "locked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try writeFile(locked.appending(path: "x.bin"), bytes: 100_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path(percentEncoded: false))
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path(percentEncoded: false))
        }

        let size = try SizeCalculator().allocatedSize(of: tmp)
        #expect(size >= 100_000)
    }

    @Test func freeSpaceIsPositive() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(try FreeSpace.available(at: tmp) > 0)
    }
}
