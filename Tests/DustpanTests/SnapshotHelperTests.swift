import Foundation
import Testing

@testable import Dustpan

/// The comparator itself: it must catch a changed picture, tolerate tiny rendering noise and skip only when the
/// recording environment differs.
@MainActor @Suite struct SnapshotHelperTests {
    private static let size = CGSize(width: 4, height: 2)

    /// An 8×4 pixel image (4×2 points at scale 2): a white field with a black left column, so it is not blank.
    private static func image(_ change: (inout [UInt8]) -> Void = { _ in }) -> Snapshot.Image {
        let (width, height) = (8, 4)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            for channel in 0..<3 { pixels[row * width * 4 + channel] = 0 }
            pixels[row * width * 4 + 4] = 128
        }
        change(&pixels)
        return Snapshot.Image(width: width, height: height, pixels: pixels)
    }

    private static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(
            path: "dustpan-snapshot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func record(_ image: Snapshot.Image, in dir: URL) {
        #expect(Snapshot.compare(image, named: "probe", references: dir, recording: true) == .recorded)
    }

    @Test func toleranceCountsOnlyChannelsOffByMoreThanEight() {
        let base = Self.image()
        #expect(base.differingShare(from: Self.image { $0[40] -= 8 }, tolerance: 8) == 0)
        #expect(base.differingShare(from: Self.image { $0[40] -= 9 }, tolerance: 8) == 1.0 / 32)
        #expect(base.differingShare(from: Self.image { $0[43] -= 9 }, tolerance: 8) == 1.0 / 32, "alpha counts too")
        let diff = base.diff(from: Self.image { $0[40] -= 9 }, tolerance: 8)
        #expect(Array(diff.pixels[40..<44]) == [255, 0, 0, 255])
        #expect(Array(diff.pixels[44..<48]) != [255, 0, 0, 255])
    }

    @Test func identicalPictureMatches() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        record(Self.image(), in: dir)
        #expect(Snapshot.compare(Self.image(), named: "probe", references: dir, inCI: false) == .matched)
        let sidecar = try JSONDecoder().decode(
            Snapshot.Environment.self, from: Data(contentsOf: dir.appending(path: "probe.json")))
        #expect(sidecar.osMajor == ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        #expect(!sidecar.xcode.isEmpty)
    }

    @Test func changedPictureFailsAndLeavesActualAndDiff() throws {
        let dir = try Self.tempDir()
        let failures = try Self.tempDir()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: failures)
        }
        record(Self.image(), in: dir)
        // One pixel of 32 is 3%: far over the share allowed.
        let changed = Self.image { $0[40] = 0 }
        guard case .failed(let message) = Snapshot.compare(changed, named: "probe", references: dir, failures: failures, inCI: false)
        else {
            Issue.record("a changed picture must fail")
            return
        }
        #expect(message.contains("3.12% of pixels differ"))
        // A tiny share passes: anti-aliasing noise.
        #expect(Snapshot.maxDifferingShare < 1.0 / 32)
        #expect(FileManager.default.fileExists(atPath: failures.appending(path: "probe.actual.png").path))
        #expect(FileManager.default.fileExists(atPath: failures.appending(path: "probe.diff.png").path))
    }

    @Test func missingReferenceFails() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard case .failed(let message) = Snapshot.compare(Self.image(), named: "absent", references: dir, failures: dir)
        else {
            Issue.record("a missing reference must fail")
            return
        }
        #expect(message.contains("DUSTPAN_RECORD_SNAPSHOTS=1"))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "absent.actual.png").path))
    }

    @Test func blankOrWrongSizeRenderingBreaksTheInvariants() {
        #expect(Snapshot.invariantProblems(Self.image(), size: Self.size).isEmpty)
        let blank = Snapshot.Image(width: 8, height: 4, pixels: [UInt8](repeating: 255, count: 128))
        #expect(Snapshot.invariantProblems(blank, size: Self.size) == ["the rendering is blank"])
        #expect(Snapshot.invariantProblems(Self.image(), size: CGSize(width: 8, height: 4)).count == 1)
    }

    @Test func otherOSOrRegionSkipsOnlyThePixelComparison() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        record(Self.image(), in: dir)
        let sidecar = dir.appending(path: "probe.json")
        var recorded = try JSONDecoder().decode(Snapshot.Environment.self, from: Data(contentsOf: sidecar))
        recorded.osMajor -= 1
        recorded.osVersion = "\(recorded.osMajor).0.0"
        try JSONEncoder().encode(recorded).write(to: sidecar)

        let changed = Self.image { $0[40] = 0 }
        #expect(
            Snapshot.compare(changed, named: "probe", references: dir, inCI: false)
                == .skipped("reference recorded on macOS \(recorded.osVersion), running macOS \(Snapshot.Environment.current().osVersion)"))

        let running = Snapshot.Environment.current()
        #expect(running.incompatibility(with: running) == nil)
        var otherRegion = running
        otherRegion.byteCountSample = "1.23 GB (other)"
        #expect(otherRegion.incompatibility(with: running)?.contains("byte counts") == true)
    }

    /// A reference whose sidecar says another macOS: the comparison will be skipped.
    private func recordOnOtherOS(in dir: URL) throws {
        record(Self.image(), in: dir)
        let sidecar = dir.appending(path: "probe.json")
        var recorded = try JSONDecoder().decode(Snapshot.Environment.self, from: Data(contentsOf: sidecar))
        recorded.osMajor -= 1
        recorded.osVersion = "\(recorded.osMajor).0.0"
        try JSONEncoder().encode(recorded).write(to: sidecar)
    }

    /// Rewrites the sidecar of `probe` with `change` applied to its JSON.
    private func editSidecar(in dir: URL, _ change: (inout [String: Any]) -> Void) throws {
        let sidecar = dir.appending(path: "probe.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: sidecar)
    }

    @Test func otherXcodeMajorSkips() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        record(Self.image(), in: dir)
        let running = Snapshot.Environment.current()
        let major = try #require(running.xcodeMajor, "tests run under a readable Xcode version")
        try editSidecar(in: dir) { $0["xcode"] = "Xcode \(major - 1).0 Build version 1A1" }
        guard case .skipped(let reason) = Snapshot.compare(Self.image(), named: "probe", references: dir, inCI: false)
        else {
            Issue.record("another Xcode major must skip")
            return
        }
        #expect(reason.contains("reference recorded with Xcode \(major - 1).0"))
        // The same major with another minor still compares.
        try editSidecar(in: dir) { $0["xcode"] = "Xcode \(major).99 Build version 1A1" }
        #expect(Snapshot.compare(Self.image(), named: "probe", references: dir, inCI: false) == .matched)
    }

    @Test func sidecarWithoutXcodeSkips() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        record(Self.image(), in: dir)
        try editSidecar(in: dir) { $0["xcode"] = nil }
        guard case .skipped(let reason) = Snapshot.compare(Self.image(), named: "probe", references: dir, inCI: false)
        else {
            Issue.record("a sidecar without xcode must skip, not fail")
            return
        }
        #expect(reason.contains("unknown Xcode"))
    }

    @Test func ciSkipsAMatchingReferenceButNotAMissingOne() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        record(Self.image(), in: dir)
        let changed = Self.image { $0[40] = 0 }
        #expect(Snapshot.compare(changed, named: "probe", references: dir, inCI: true) == .skipped("running in CI (CI=true)"))
        guard case .failed = Snapshot.compare(changed, named: "absent", references: dir, failures: dir, inCI: true)
        else {
            Issue.record("a missing reference must fail even in CI")
            return
        }
    }

    @Test func requiredComparisonFailsInCI() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        record(Self.image(), in: dir)
        withKnownIssue {
            Snapshot.assertMatches(
                Self.image(), named: "probe", size: Self.size, references: dir, requireComparison: true, inCI: true)
        } matching: { issue in
            issue.isFailure && "\(issue)".contains("required by DUSTPAN_REQUIRE_SNAPSHOTS=1 but cannot run: running in CI")
        }
    }

    #if compiler(>=6.2)
        @Test func skippedComparisonIsAWarningNotSilence() throws {
            let dir = try Self.tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try recordOnOtherOS(in: dir)
            // Exactly one issue, a warning naming the skip; an error would not match and fail the test.
            withKnownIssue {
                Snapshot.assertMatches(
                    Self.image(), named: "probe", size: Self.size, references: dir, requireComparison: false, inCI: false)
            } matching: { issue in
                issue.severity == .warning && "\(issue)".contains("probe: pixel comparison skipped: reference recorded on macOS")
            }
        }
    #endif

    @Test func requiredComparisonTurnsASkipIntoAFailure() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try recordOnOtherOS(in: dir)
        withKnownIssue {
            Snapshot.assertMatches(
                Self.image(), named: "probe", size: Self.size, references: dir, requireComparison: true, inCI: false)
        } matching: { issue in
            issue.isFailure && "\(issue)".contains("probe: pixel comparison required by DUSTPAN_REQUIRE_SNAPSHOTS=1")
        }
    }
}
