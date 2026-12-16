import Foundation
import Testing

@testable import DustpanCore

struct AppRemoverTests {
    private let bundleID = "com.example.sample"

    private struct Bench {
        let home: TempHome
        let root: URL
        let app: URL
        let item: AppItem
        let recycler: FakeRecycler
    }

    private func bench(recycler: FakeRecycler? = nil, selectable: Bool = true) throws -> Bench {
        let home = try TempHome()
        let root = try home.folder("Applications")
        let app = try AppFixture.makeApp(
            in: root, fileName: "Sample", bundleID: bundleID, name: "Sample", version: "1", payloadBytes: 2000)
        let info = AppBundleReader.read(app)!
        let item = AppItem(
            id: canonicalURL(app)!, root: root, info: info, bundleSize: 10_000, selectable: selectable)
        return Bench(home: home, root: root, app: app, item: item, recycler: try recycler ?? FakeRecycler())
    }

    private func remover(_ bench: Bench, running: [RunningApp] = []) -> AppRemover {
        AppRemover(recycler: bench.recycler, running: FakeRunningApps(apps: running))
    }

    private let quiet = UsageSnapshot(paths: ["/nonexistent-dustpan-usage"])

    private func expectRefused(
        _ bench: Bench, _ expected: AppFailure, item: AppItem? = nil, usage: UsageSnapshot? = nil,
        running: [RunningApp] = [], sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await remover(bench, running: running).removeBundle(item ?? bench.item, usage: usage ?? quiet)
            Issue.record("expected \(expected)", sourceLocation: sourceLocation)
        } catch {
            #expect(error as? AppFailure == expected, sourceLocation: sourceLocation)
        }
        #expect(bench.recycler.calls.isEmpty, sourceLocation: sourceLocation)
    }

    @Test func recyclesCheckedBundle() async throws {
        let bench = try bench()
        let trashedTo = try await remover(bench).removeBundle(bench.item, usage: quiet)
        #expect(bench.recycler.calls == [bench.item.id])
        #expect(trashedTo?.lastPathComponent == "Sample.app")
        #expect(!FileManager.default.fileExists(atPath: bench.item.id.path(percentEncoded: false)))
    }

    @Test func replacedBundleIsRefused() async throws {
        let bench = try bench()
        try AppFixture.writePlist(
            ["CFBundleIdentifier": "com.example.other"], to: bench.app.appending(path: "Contents/Info.plist"))
        await expectRefused(bench, .changed)
    }

    @Test func symlinkedBundleIsRefused() async throws {
        let bench = try bench()
        let copy = try bench.home.folder("Elsewhere")
        try FileManager.default.moveItem(at: bench.app, to: copy.appending(path: "Sample.app"))
        try FileManager.default.createSymbolicLink(
            at: bench.app, withDestinationURL: copy.appending(path: "Sample.app"))
        await expectRefused(bench, .changed)
    }

    /// The root is replaced by a symlink to a copy: the bundle's realpath moves, so it is not what was shown.
    @Test func symlinkedRootIsRefused() async throws {
        let bench = try bench()
        let moved = bench.home.path("Moved")
        try FileManager.default.moveItem(at: bench.root, to: moved)
        try FileManager.default.createSymbolicLink(at: bench.root, withDestinationURL: moved)
        await expectRefused(bench, .changed)
    }

    @Test func movedOutOfRootIsRefused() async throws {
        let bench = try bench()
        var item = bench.item
        item.root = try bench.home.folder("OtherRoot")
        await expectRefused(bench, .outsideRoot, item: item)
    }

    @Test func launchedAfterScanIsRefused() async throws {
        let byURL = try bench()
        await expectRefused(
            byURL, .running, running: [RunningApp(bundleURL: byURL.item.id, bundleID: nil, processID: 42)])
        let byID = try bench()
        await expectRefused(
            byID, .running, running: [RunningApp(bundleURL: nil, bundleID: bundleID, processID: 43)])
    }

    @Test func otherRunningAppDoesNotBlock() async throws {
        let bench = try bench()
        let other = RunningApp(bundleURL: bench.root.appending(path: "Other.app"), bundleID: "com.example.other", processID: 1)
        _ = try await remover(bench, running: [other]).removeBundle(bench.item, usage: quiet)
        #expect(bench.recycler.calls == [bench.item.id])
    }

    @Test func bundleInUseIsRefused() async throws {
        let bench = try bench()
        let open = bench.item.id.appending(path: "Contents/MacOS/payload").path(percentEncoded: false)
        await expectRefused(bench, .inUse, usage: UsageSnapshot(paths: [open]))
        await expectRefused(bench, .inUse, usage: .everythingInUse)
    }

    @Test func goneBundleIsGone() async throws {
        let bench = try bench()
        try FileManager.default.removeItem(at: bench.app)
        await expectRefused(bench, .gone)
    }

    @Test func notSelectableIsNotAllowed() async throws {
        let bench = try bench(selectable: false)
        await expectRefused(bench, .notAllowed)
    }

    @Test func recycleErrorIsReported() async throws {
        let bench = try bench(recycler: FakeRecycler(failure: RecycleBoom()))
        do {
            _ = try await remover(bench).removeBundle(bench.item, usage: quiet)
            Issue.record("expected failure")
        } catch {
            #expect(error as? AppFailure == .recycleFailed("user cancelled"))
        }
        #expect(bench.recycler.calls == [bench.item.id])
        #expect(FileManager.default.fileExists(atPath: bench.item.id.path(percentEncoded: false)))
    }

    /// Finder answered without an error, yet the bundle is still there: not removed, and said so.
    @Test func bundleLeftInPlaceIsNotMoved() async throws {
        let bench = try bench(recycler: FakeRecycler(moves: false))
        do {
            _ = try await remover(bench).removeBundle(bench.item, usage: quiet)
            Issue.record("expected notMoved")
        } catch {
            #expect(error as? AppFailure == .notMoved)
        }
        #expect(bench.recycler.calls == [bench.item.id])
        #expect(FileManager.default.fileExists(atPath: bench.item.id.path(percentEncoded: false)))
    }

    /// The running list is read before the filesystem checks, but a bundle that fails them is still reported for
    /// that, not as running: the order of the refusals is unchanged.
    @Test func filesystemRefusalStillComesBeforeRunning() async throws {
        let bench = try bench()
        try FileManager.default.removeItem(at: bench.app)
        await expectRefused(
            bench, .gone, running: [RunningApp(bundleURL: nil, bundleID: bundleID, processID: 44)])
        let busy = try self.bench()
        await expectRefused(
            busy, .inUse, usage: .everythingInUse,
            running: [RunningApp(bundleURL: nil, bundleID: bundleID, processID: 45)])
    }
}
