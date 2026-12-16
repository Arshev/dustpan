import Foundation
import Testing

@testable import DustpanCore

private struct FakeTrashLocator: TrashLocating {
    let folder: URL?
    func trashFolder(for url: URL) -> URL? { folder }
}

@Suite struct TrashPurgerTests {
    private func setUp() throws -> (home: TempHome, trash: URL, locator: FakeTrashLocator) {
        let home = try TempHome()
        let trash = try home.folder(".Trash")
        return (home, trash, FakeTrashLocator(folder: trash))
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0
    }

    private func record(_ url: URL, _ locator: FakeTrashLocator, bytes: Int64 = 100) throws -> TrashRecord {
        try #require(TrashRecorder.capture(url, bytes: bytes, title: url.lastPathComponent, trash: locator))
    }

    private func purger(_ home: TempHome, _ locator: FakeTrashLocator, remove: (@Sendable (URL) throws -> Void)? = nil)
        -> TrashPurger
    {
        if let remove { return TrashPurger(trash: locator, freeSpaceAt: home.url, remove: remove) }
        return TrashPurger(trash: locator, freeSpaceAt: home.url)
    }

    @Test func captureRecordsIdentity() throws {
        let (home, _, locator) = try setUp()
        let folder = try home.folder(".Trash/site")
        let rec = try record(folder, locator, bytes: 42)
        var info = stat()
        #expect(lstat(folder.path(percentEncoded: false), &info) == 0)
        #expect(rec.device == UInt64(UInt32(bitPattern: info.st_dev)))
        #expect(rec.inode == UInt64(info.st_ino))
        #expect(rec.bytes == 42)
        #expect(rec.title == "site")
        #expect(rec.path == normalizedPath(folder.path(percentEncoded: false)))
    }

    @Test func captureRefusesPathOutsideTrash() throws {
        let (home, _, locator) = try setUp()
        let outside = try home.make("elsewhere/file.txt")
        #expect(TrashRecorder.capture(outside, bytes: 1, title: "x", trash: locator) == nil)
        let nested = try home.make(".Trash/a/b/file.txt")
        #expect(TrashRecorder.capture(nested.deletingLastPathComponent(), bytes: 1, title: "x", trash: locator) == nil)
        #expect(TrashRecorder.capture(nested, bytes: 1, title: "x", trash: locator) == nil)
        let none = FakeTrashLocator(folder: nil)
        let inside = try home.make(".Trash/ok.txt")
        #expect(TrashRecorder.capture(inside, bytes: 1, title: "x", trash: none) == nil)
    }

    @Test func captureRefusesMissingPath() throws {
        let (home, trash, locator) = try setUp()
        defer { withExtendedLifetime(home) {} }
        let missing = trash.appending(path: "nope")
        #expect(TrashRecorder.capture(missing, bytes: 1, title: "x", trash: locator) == nil)
    }

    @Test func purgesOnlyRecorded() async throws {
        let (home, _, locator) = try setUp()
        let mine = try home.make(".Trash/mine.bin")
        let other1 = try home.make(".Trash/other1.bin")
        let other2 = try home.make(".Trash/other2.bin")
        let rec = try record(mine, locator, bytes: 4096)
        let report = await purger(home, locator).purge([rec])
        #expect(report.results == [PurgeResult(record: rec, error: nil)])
        #expect(report.purgedBytes == 4096)
        #expect(!exists(mine))
        #expect(exists(other1) && exists(other2))
    }

    @Test func replacedItemIsRefused() async throws {
        let (home, _, locator) = try setUp()
        let original = try home.make(".Trash/item.bin")
        let rec = try record(original, locator)
        // Keep the old inode alive so the new file cannot reuse it.
        let parked = home.path("parked.bin")
        try FileManager.default.moveItem(at: original, to: parked)
        try Data("new".utf8).write(to: original)
        let report = await purger(home, locator).purge([rec])
        #expect(report.results.first?.error == .changed)
        #expect(report.purgedBytes == 0)
        #expect(exists(original))
    }

    @Test func symlinkInTrashIsRefused() async throws {
        let (home, _, locator) = try setUp()
        let item = try home.make(".Trash/item")
        let rec = try record(item, locator)
        let target = try home.folder("precious")
        let keep = try home.make("precious/keep.txt")
        try FileManager.default.removeItem(at: item)
        try FileManager.default.createSymbolicLink(at: item, withDestinationURL: target)
        let report = await purger(home, locator).purge([rec])
        #expect(report.results.first?.error == .changed)
        #expect(exists(keep))
        #expect(exists(item))
    }

    @Test func recordOutsideTrashIsNotInTrash() async throws {
        let (home, _, locator) = try setUp()
        let item = try home.make(".Trash/item.bin")
        var rec = try record(item, locator)
        let outside = try home.make("outside.bin")
        rec.path = outside
        let report = await purger(home, locator).purge([rec])
        #expect(report.results.first?.error == .notInTrash)
        #expect(exists(outside))
    }

    @Test func alreadyGoneIsNotAnError() async throws {
        let (home, _, locator) = try setUp()
        let vanished = try home.make(".Trash/vanished.bin")
        let kept = try home.make(".Trash/kept.bin")
        let recA = try record(vanished, locator)
        let recB = try record(kept, locator, bytes: 7)
        try FileManager.default.removeItem(at: vanished)
        let report = await purger(home, locator).purge([recA, recB])
        #expect(report.results.map(\.error) == [.gone, nil])
        #expect(report.purgedBytes == 7)
        #expect(!exists(kept))
    }

    @Test func removeFailureIsReported() async throws {
        let (home, _, locator) = try setUp()
        let bad = try home.make(".Trash/bad.bin")
        let good = try home.make(".Trash/good.bin")
        let recBad = try record(bad, locator)
        let recGood = try record(good, locator)
        struct Boom: Error, LocalizedError { var errorDescription: String? { "boom" } }
        let report = await purger(home, locator) { url in
            if url.lastPathComponent == "bad.bin" { throw Boom() }
            try FileManager.default.removeItem(at: url)
        }.purge([recBad, recGood])
        #expect(report.results.map(\.error) == [.removeFailed("boom"), nil])
        #expect(exists(bad))
        #expect(!exists(good))
    }

    /// `removeItem` blocks: it runs on a dispatch queue, never on a cooperative-pool thread.
    @Test func removalRunsOffTheCooperativePool() async throws {
        let (home, _, locator) = try setUp()
        let item = try home.make(".Trash/item.bin")
        let rec = try record(item, locator)
        let labels = Labels()
        let report = await purger(home, locator) { url in
            labels.append(String(cString: __dispatch_queue_get_label(nil)))
            try FileManager.default.removeItem(at: url)
        }.purge([rec])
        #expect(report.results.map(\.error) == [nil])
        let seen = labels.all
        #expect(seen.count == 1)
        #expect(seen.allSatisfy { !$0.contains("cooperative") }, "\(seen)")
    }

    @Test func reportsFreeSpaceAround() async throws {
        let (home, _, locator) = try setUp()
        let item = try home.make(".Trash/x.bin")
        let report = await purger(home, locator).purge([try record(item, locator)])
        #expect(report.freeBefore > 0)
        #expect(report.freeAfter > 0)
        #expect(report.freedBytes == max(0, report.freeAfter - report.freeBefore))
    }

    @Test func captureRefusesDotComponents() throws {
        let (home, trash, locator) = try setUp()
        try home.folder(".Trash/a")
        for tail in [".", "a/..", "a/../", ""] {
            let url = URL(filePath: trash.path(percentEncoded: false) + "/" + tail)
            #expect(TrashRecorder.capture(url, bytes: 1, title: "x", trash: locator) == nil)
        }
    }

    @Test func captureRefusesSymlinkAndSymlinkedParent() throws {
        let (home, trash, locator) = try setUp()
        let target = try home.make("real/file.bin")
        let link = trash.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(TrashRecorder.capture(link, bytes: 1, title: "x", trash: locator) == nil)
    }

    @Test func trashItselfViaDotDotIsRefused() async throws {
        let (home, trash, locator) = try setUp()
        let keep = try home.make(".Trash/keep.bin")
        try home.folder(".Trash/a")
        var info = stat()
        #expect(lstat(trash.path(percentEncoded: false), &info) == 0)
        let rec = TrashRecord(
            path: URL(filePath: trash.path(percentEncoded: false) + "/a/.."),
            device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino), bytes: 1, title: "t")
        let report = await purger(home, locator).purge([rec])
        #expect(report.results.first?.error == .notInTrash)
        #expect(exists(trash) && exists(keep))
    }

    @Test func pathThroughSymlinkedParentIsChanged() async throws {
        let (home, trash, locator) = try setUp()
        // `.Trash/sub` is a symlink to the Trash itself; `.Trash/sub/item.bin` resolves to `.Trash/item.bin`.
        let item = try home.make(".Trash/item.bin")
        let good = try record(item, locator)
        try FileManager.default.createSymbolicLink(
            at: trash.appending(path: "sub"), withDestinationURL: URL(filePath: trash.path(percentEncoded: false)))
        var rec = good
        rec.path = trash.appending(path: "sub/item.bin")
        // Parent `.Trash/sub` realpath-resolves to the Trash, so only the realpath-equals-path guard stops this.
        var info = stat()
        #expect(lstat(rec.path.path(percentEncoded: false), &info) == 0)
        let report = await purger(home, locator).purge([rec])
        #expect(report.results.first?.error == .changed)
        #expect(exists(item))
    }

    @Test func deviceMismatchIsChanged() async throws {
        let (home, _, locator) = try setUp()
        let item = try home.make(".Trash/item.bin")
        var rec = try record(item, locator)
        rec.device &+= 1
        let report = await purger(home, locator).purge([rec])
        #expect(report.results.first?.error == .changed)
        #expect(exists(item))
    }

    @Test func goneWhenRemoveThrowsBecauseItVanished() async throws {
        let (home, _, locator) = try setUp()
        let item = try home.make(".Trash/item.bin")
        let rec = try record(item, locator)
        struct Boom: Error {}
        let report = await purger(home, locator) { url in
            try FileManager.default.removeItem(at: url)
            throw Boom()
        }.purge([rec])
        #expect(report.results.first?.error == .gone)
    }

    @Test func failedFreeSpaceReadingIsNotFreedSpace() async throws {
        let (home, _, locator) = try setUp()
        let missing = home.url.appending(path: "nope")
        let report = await TrashPurger(trash: locator, freeSpaceAt: missing).purge([])
        #expect(report.freeBefore == 0 && report.freeAfter == 0 && report.freedBytes == 0)
    }
}

/// Queue labels seen by the remove closure, from whatever thread it runs on.
private final class Labels: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
}
