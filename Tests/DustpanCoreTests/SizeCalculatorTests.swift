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

    // MARK: getattrlistbulk walk

    private let fourMB = 4 * 1024 * 1024

    private func makeDir(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// A full APFS clone of `source`, made the way `cp -c` does.
    private func clone(_ source: URL, to target: URL) throws {
        let result = clonefile(source.path(percentEncoded: false), target.path(percentEncoded: false), 0)
        try #require(result == 0, "clonefile failed: errno \(errno)")
    }

    private func runDitto(_ arguments: [String]) throws {
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = arguments
        try ditto.run()
        ditto.waitUntilExit()
        try #require(ditto.terminationStatus == 0, "ditto \(arguments.joined(separator: " ")) failed")
    }

    @Test func matchesOracleWithoutClones() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appending(path: "root", directoryHint: .isDirectory)
        let deep = root.appending(path: "a/b/c", directoryHint: .isDirectory)
        try makeDir(deep)
        try writeFile(root.appending(path: "top.bin"), bytes: 300_000)
        try writeFile(deep.appending(path: "deep.bin"), bytes: 1_234_567)
        try writeFile(root.appending(path: "a/empty.bin"), bytes: 0)

        let linked = root.appending(path: "a/linked.bin")
        try writeFile(linked, bytes: 700_000)
        try FileManager.default.linkItem(at: linked, to: deep.appending(path: "linked-again.bin"))

        let outside = tmp.appending(path: "outside", directoryHint: .isDirectory)
        try makeDir(outside)
        try writeFile(outside.appending(path: "big.bin"), bytes: fiveMB)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "file-link"), withDestinationURL: outside.appending(path: "big.bin"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "dir-link"), withDestinationURL: outside)

        let sparse = root.appending(path: "a/sparse.bin")
        #expect(FileManager.default.createFile(atPath: sparse.path(percentEncoded: false), contents: nil))
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 50 * 1024 * 1024)
        try handle.write(contentsOf: Data(repeating: 0xCD, count: 10_000))
        try handle.close()

        let forked = root.appending(path: "a/b/forked.bin")
        try writeFile(forked, bytes: 20_000)
        let fork = [UInt8](repeating: 0x5A, count: 200_000)
        #expect(setxattr(forked.path(percentEncoded: false), "com.apple.ResourceFork", fork, fork.count, 0, 0) == 0)

        let plain = tmp.appending(path: "plain.txt")
        try Data(String(repeating: "compress me, dustpan; ", count: 50_000).utf8).write(to: plain)
        let compressed = deep.appending(path: "compressed.txt")
        try runDitto(["--hfsCompression", plain.path(percentEncoded: false), compressed.path(percentEncoded: false)])
        // Some systems' ditto clones the source instead of compressing it (seen on macOS 27 CI). A clone of a file
        // outside the tree rightly counts 0, so the source goes: the copy is then the only member of its clone group.
        try FileManager.default.removeItem(at: plain)
        var info = stat()
        #expect(lstat(compressed.path(percentEncoded: false), &info) == 0)
        if info.st_flags & UInt32(UF_COMPRESSED) == 0 {
            Issue.record("ditto did not compress the fixture here: the compressed-file case is not exercised", severity: .warning)
        }

        let measured = try SizeCalculator().measure(root)
        let oracle = try FoundationSizeOracle.allocatedSize(of: root)
        #expect(measured.bytes == oracle, "tree: bulk \(measured.bytes) vs oracle \(oracle)")
        #expect(measured.isUpperBound == false)
        #expect(try SizeCalculator().allocatedSize(of: root) == measured.bytes)
        for file in [linked, sparse, forked, compressed] {
            let bulk = try SizeCalculator().measure(file).bytes
            let expected = try FoundationSizeOracle.allocatedSize(of: file)
            let entry = try BulkDirectoryReader.readItem(atPath: file.path(percentEncoded: false))
            #expect(bulk == expected, "\(file.lastPathComponent): bulk \(bulk) vs oracle \(expected); \(entry)")
        }
    }

    @Test func clonePairInsideCountedOnce() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let original = tmp.appending(path: "original.bin")
        try writeFile(original, bytes: fourMB)
        try clone(original, to: tmp.appending(path: "clone.bin"))

        let one = try FoundationSizeOracle.allocatedSize(of: original)
        #expect(one >= Int64(fourMB))
        #expect(SizeCalculator.liveCloningSupport(tmp))
        #expect(try SizeCalculator().measure(tmp) == TreeSize(bytes: one, isUpperBound: false))
    }

    @Test func cloneWithPartnerOutsideCountsZero() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appending(path: "root", directoryHint: .isDirectory)
        let sibling = tmp.appending(path: "sibling", directoryHint: .isDirectory)
        try makeDir(root.appending(path: "a", directoryHint: .isDirectory))
        try makeDir(sibling)
        let original = root.appending(path: "a/original.bin")
        try writeFile(original, bytes: fourMB)
        try clone(original, to: sibling.appending(path: "clone.bin"))
        let one = try FoundationSizeOracle.allocatedSize(of: original)

        #expect(try SizeCalculator().measure(root) == TreeSize(bytes: 0, isUpperBound: false))
        #expect(try SizeCalculator().measure(original).bytes == 0)
        #expect(try SizeCalculator().measure(tmp) == TreeSize(bytes: one, isUpperBound: false))
    }

    private func fakeFileWithoutCloneAttributes(cloning: Bool) throws -> (TreeSize, URL) {
        let tmp = try makeTemp()
        let entry = BulkEntry(
            name: "file.bin", type: fsobj_type_t(VREG.rawValue), fileID: 42, linkCount: 1, allocated: 8192,
            cloneID: nil, cloneRefcount: nil)
        let sizer = SizeCalculator(
            volumeSupportsCloning: { _ in cloning }, readEntries: { _ in (device: 1, entries: [entry]) })
        return (try sizer.measure(tmp), tmp)
    }

    @Test func missingCloneAttributesOnCloningVolumeIsUpperBound() throws {
        let (size, tmp) = try fakeFileWithoutCloneAttributes(cloning: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(size == TreeSize(bytes: 8192, isUpperBound: true))
    }

    @Test func missingCloneAttributesOnPlainVolumeIsExact() throws {
        let (size, tmp) = try fakeFileWithoutCloneAttributes(cloning: false)
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(size == TreeSize(bytes: 8192, isUpperBound: false))
    }

    @Test func subdirectoryOnAnotherDeviceIsSkipped() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = try #require(canonicalURL(tmp)).path(percentEncoded: false)
        func file(_ id: UInt64, _ bytes: Int64) -> BulkEntry {
            BulkEntry(
                name: "f\(id)", type: fsobj_type_t(VREG.rawValue), fileID: id, linkCount: 1, allocated: bytes,
                cloneID: id, cloneRefcount: 1)
        }
        func dir(_ name: String) -> BulkEntry {
            BulkEntry(
                name: name, type: fsobj_type_t(VDIR.rawValue), fileID: 0, linkCount: 1, allocated: 0, cloneID: nil,
                cloneRefcount: nil)
        }
        let tree: [String: (device: UInt64, entries: [BulkEntry])] = [
            root: (1, [file(1, 100), dir("mounted"), dir("same")]),
            root + "/mounted": (2, [file(2, 5000)]),
            root + "/same": (1, [file(3, 7)]),
        ]
        let sizer = SizeCalculator(readEntries: { path in
            guard let read = tree[path] else { throw POSIXError(.ENOENT) }
            return read
        })
        #expect(try sizer.measure(tmp) == TreeSize(bytes: 107, isUpperBound: false))
    }

    /// `ATTR_CMN_ERROR`: a file whose attributes could not be read is skipped, a folder so reported is not walked,
    /// the rest of the directory still counts, and the size is not called an upper bound.
    @Test func entryWithErrorIsSkippedAlone() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = try #require(canonicalURL(tmp)).path(percentEncoded: false)
        func file(_ id: UInt64, _ bytes: Int64, error: Int32 = 0) -> BulkEntry {
            BulkEntry(
                name: "f\(id)", type: fsobj_type_t(VREG.rawValue), fileID: id, linkCount: 1, allocated: bytes,
                cloneID: id, cloneRefcount: 1, error: UInt32(error))
        }
        var locked = BulkEntry(
            name: "locked", type: fsobj_type_t(VDIR.rawValue), fileID: 9, linkCount: 1, allocated: 0, cloneID: nil,
            cloneRefcount: nil)
        locked.error = UInt32(EACCES)
        // An entry with only its name and the error: no type, no size, no clone facts.
        let bare = BulkEntry(
            name: "bare", type: fsobj_type_t(VNON.rawValue), fileID: 0, linkCount: 1, allocated: 0, cloneID: nil,
            cloneRefcount: nil, error: UInt32(EIO))
        let tree: [String: (device: UInt64, entries: [BulkEntry])] = [
            root: (1, [file(1, 100), file(2, 5000, error: EIO), locked, bare, file(3, 7)]),
            root + "/locked": (1, [file(4, 900)]),
        ]
        let sizer = SizeCalculator(
            volumeSupportsCloning: { _ in true },
            readEntries: { path in
                guard let read = tree[path] else { throw POSIXError(.ENOENT) }
                return read
            })
        #expect(try sizer.measure(tmp) == TreeSize(bytes: 107, isUpperBound: false))
    }

    @Test func deepTreeKeepsOneDescriptorOpen() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        var bottom = tmp
        for _ in 0..<300 { bottom = bottom.appending(path: "d", directoryHint: .isDirectory) }
        try makeDir(bottom)
        try writeFile(bottom.appending(path: "leaf.bin"), bytes: 100_000)

        let size = try SizeCalculator().measure(tmp)
        #expect(size.bytes == (try FoundationSizeOracle.allocatedSize(of: tmp)))
        #expect(size.bytes >= 100_000)
    }

    @Test func freeSpaceIsPositive() throws {
        let tmp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(try FreeSpace.available(at: tmp) > 0)
    }
}
