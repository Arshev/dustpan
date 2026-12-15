import AppKit
import SwiftUI
import Testing

@testable import Dustpan

/// Native screenshot tests: a SwiftUI view is hosted in an offscreen window (`NSHostingView`, so AppKit-backed
/// controls such as checkboxes and scroll views draw for real, which `ImageRenderer` cannot do on macOS), drawn at
/// scale 2 and compared with a reference PNG in `__Snapshots__`.
///
/// - `DUSTPAN_RECORD_SNAPSHOTS=1` writes the references instead of comparing.
/// - Each reference has a JSON sidecar with the environment it was recorded in. On another macOS major version,
///   another Xcode major version (or a sidecar without one), or where the Mac's region formats byte counts
///   differently, the view still renders and basic invariants are checked, but the pixel comparison is skipped and
///   reported as a test warning. The same happens when `CI=true` (GitHub Actions sets it): runner hardware and
///   toolchain differ from the recording Mac. `DUSTPAN_REQUIRE_SNAPSHOTS=1` makes any such skip a failure.
/// - On a mismatch the actual image and a diff land in `.build/snapshot-failures/`.
@MainActor enum Snapshot {
    enum Look: String, CaseIterable, Sendable {
        case light, dark
        var colorScheme: ColorScheme { self == .dark ? .dark : .light }
        var appearance: NSAppearance { NSAppearance(named: self == .dark ? .darkAqua : .aqua)! }
    }

    static let languages = ["en", "ru"]
    static let scale = 2
    /// A pixel differs when one channel differs by more than this.
    static let channelTolerance = 8
    /// The comparison fails when more than this share of the pixels differ. Renders on one Mac agree exactly run to
    /// run, so this only absorbs anti-aliasing noise; changing one badge colour on the results screen moves 0.11%.
    static let maxDifferingShare = 0.0005

    struct Environment: Codable, Equatable {
        var osMajor: Int
        var osVersion: String
        var xcode: String
        /// How this Mac formats a byte count: the region decides the decimal separator.
        var byteCountSample: String

        init(osMajor: Int, osVersion: String, xcode: String, byteCountSample: String) {
            self.osMajor = osMajor
            self.osVersion = osVersion
            self.xcode = xcode
            self.byteCountSample = byteCountSample
        }

        /// A sidecar without `xcode` decodes with an empty one, which never matches a running Xcode.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            osMajor = try container.decode(Int.self, forKey: .osMajor)
            osVersion = try container.decode(String.self, forKey: .osVersion)
            xcode = try container.decodeIfPresent(String.self, forKey: .xcode) ?? ""
            byteCountSample = try container.decode(String.self, forKey: .byteCountSample)
        }

        /// The Xcode major version from "Xcode 27.2 Build version 27B52"; nil when it cannot be read.
        var xcodeMajor: Int? {
            let words = xcode.split(separator: " ")
            guard words.count >= 2, words[0] == "Xcode" else { return nil }
            return words[1].split(separator: ".").first.flatMap { Int($0) }
        }

        @MainActor static func current(xcode: String = Snapshot.xcodeVersion()) -> Environment {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            return Environment(
                osMajor: os.majorVersion, osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                xcode: xcode, byteCountSample: formattedBytes(1_234_567_890))
        }

        /// Why pixels recorded in `self` cannot be compared here; nil when they can.
        func incompatibility(with running: Environment) -> String? {
            if osMajor != running.osMajor {
                return "reference recorded on macOS \(osVersion), running macOS \(running.osVersion)"
            }
            if xcodeMajor == nil || xcodeMajor != running.xcodeMajor {
                let recorded = xcode.isEmpty ? "unknown Xcode" : xcode
                return "reference recorded with \(recorded), running \(running.xcode)"
            }
            if byteCountSample != running.byteCountSample {
                return "byte counts format as \"\(running.byteCountSample)\" here, \"\(byteCountSample)\" when recorded"
            }
            return nil
        }
    }

    static let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let referenceDir = packageRoot.appending(path: "Tests/DustpanTests/__Snapshots__", directoryHint: .isDirectory)
    static let failureDir = packageRoot.appending(path: ".build/snapshot-failures", directoryHint: .isDirectory)
    /// `CI=true`, as GitHub Actions sets it: pixels are not compared on a runner.
    static var isCI: Bool { ProcessInfo.processInfo.environment["CI"] == "true" }
    static var isRecording: Bool { ProcessInfo.processInfo.environment["DUSTPAN_RECORD_SNAPSHOTS"] == "1" }

    // MARK: Rendering

    /// Draws `view` at `size` points in the given look, once per language, after letting the views settle (tasks,
    /// animations): at least `settle`, then until the picture stops changing. The windows settle together.
    static func render(
        _ view: some View, size: CGSize, look: Look, languages: [String], settle: Duration = .milliseconds(150)
    ) async -> [Image] {
        // The windows must stay alive while the views settle: a view does not retain its window.
        let windows = languages.map { language in
            let host = NSHostingView(
                rootView: view
                    .environment(\.locale, Locale(identifier: language))
                    .environment(\.colorScheme, look.colorScheme)
                    .environment(\.fixedNow, Fixture.now)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .background(Color(nsColor: .windowBackgroundColor)))
            host.frame = CGRect(origin: .zero, size: size)
            let window = SnapshotWindow(
                contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = look.appearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return window
        }
        try? await Task.sleep(for: settle)
        // Then until three captures in a row agree, so a busy machine still gets the final frame.
        var images = windows.map { capture($0, size: size) }
        var agreeing = 0
        for _ in 0..<50 where agreeing < 2 {
            try? await Task.sleep(for: .milliseconds(120))
            let next = windows.map { capture($0, size: size) }
            agreeing = zip(images, next).allSatisfy { $0.pixels == $1.pixels } ? agreeing + 1 : 0
            images = next
        }
        for window in windows {
            window.contentView = nil
            window.close()
        }
        return images
    }

    private static func capture(_ window: NSWindow, size: CGSize) -> Image {
        let host = window.contentView!
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB,
            bytesPerRow: 0, bitsPerPixel: 32)!.retagging(with: .sRGB)!
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return Image(rep.cgImage!)
    }

    // MARK: Assertion

    enum Outcome: Equatable {
        case matched, recorded, skipped(String), failed(String)
    }

    /// Checks the invariants, then compares `image` with the reference `name` (or records it). The pixel comparison
    /// is skipped, with a message, when the reference was recorded in an incompatible environment.
    static func assertMatches(
        _ image: Image, named name: String, size: CGSize, references: URL = referenceDir,
        requireComparison: Bool = isComparisonRequired, inCI: Bool = isCI, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for problem in invariantProblems(image, size: size) {
            Issue.record("\(name): \(problem)", sourceLocation: sourceLocation)
        }
        switch compare(image, named: name, references: references, inCI: inCI) {
        case .matched, .recorded: break
        case .skipped(let reason):
            reportSkip(name: name, reason: reason, required: requireComparison, sourceLocation: sourceLocation)
        case .failed(let message): Issue.record("\(name): \(message)", sourceLocation: sourceLocation)
        }
    }

    /// `DUSTPAN_REQUIRE_SNAPSHOTS=1`: a skipped pixel comparison fails instead of warning.
    static var isComparisonRequired: Bool { ProcessInfo.processInfo.environment["DUSTPAN_REQUIRE_SNAPSHOTS"] == "1" }

    /// A skip is never silent: a warning in the test results, or a failure when the comparison is required.
    private static func reportSkip(name: String, reason: String, required: Bool, sourceLocation: SourceLocation) {
        if required {
            Issue.record(
                "\(name): pixel comparison required by DUSTPAN_REQUIRE_SNAPSHOTS=1 but cannot run: \(reason)",
                sourceLocation: sourceLocation)
            return
        }
        let message = "\(name): pixel comparison skipped: \(reason); re-record on this system to compare"
        #if compiler(>=6.2)
            Issue.record(Comment(rawValue: message), severity: .warning, sourceLocation: sourceLocation)
        #else
            // Toolchains before Swift 6.2 have no warning issues: say it on its own line.
            print("WARNING: snapshot \(message)")
        #endif
    }

    /// What is wrong with a rendering whatever the reference: the wrong size, or a blank picture.
    static func invariantProblems(_ image: Image, size: CGSize) -> [String] {
        var problems: [String] = []
        if image.width != Int(size.width) * scale || image.height != Int(size.height) * scale {
            problems.append("rendered \(image.width)×\(image.height), expected \(size) at scale \(scale)")
        }
        if !image.distinctColors(atLeast: 3) { problems.append("the rendering is blank") }
        return problems
    }

    static func compare(
        _ image: Image, named name: String, references: URL = referenceDir, failures: URL = failureDir,
        recording: Bool = isRecording, inCI: Bool = isCI
    ) -> Outcome {
        let png = references.appending(path: "\(name).png")
        let sidecar = references.appending(path: "\(name).json")
        if recording {
            do {
                try FileManager.default.createDirectory(at: references, withIntermediateDirectories: true)
                try image.png().write(to: png)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(Environment.current(xcode: xcodeVersion())).write(to: sidecar)
                return .recorded
            } catch {
                return .failed("could not record: \(error)")
            }
        }
        guard let data = try? Data(contentsOf: png), let reference = Image(png: data),
            let recorded = try? JSONDecoder().decode(Environment.self, from: Data(contentsOf: sidecar))
        else {
            saveFailure(name, actual: image, diff: nil, to: failures)
            return .failed("no reference; record with DUSTPAN_RECORD_SNAPSHOTS=1 swift test")
        }
        if inCI { return .skipped("running in CI (CI=true)") }
        if let reason = recorded.incompatibility(with: .current()) { return .skipped(reason) }
        guard reference.width == image.width, reference.height == image.height else {
            saveFailure(name, actual: image, diff: nil, to: failures)
            return .failed(
                "size \(image.width)×\(image.height), reference \(reference.width)×\(reference.height)")
        }
        let share = image.differingShare(from: reference, tolerance: channelTolerance)
        guard share <= maxDifferingShare else {
            saveFailure(name, actual: image, diff: image.diff(from: reference, tolerance: channelTolerance), to: failures)
            return .failed(
                "\(String(format: "%.2f", share * 100))% of pixels differ (allowed \(maxDifferingShare * 100)%); see \(failures.path(percentEncoded: false))")
        }
        return .matched
    }

    private static func saveFailure(_ name: String, actual: Image, diff: Image?, to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? actual.png().write(to: directory.appending(path: "\(name).actual.png"))
        if let diff { try? diff.png().write(to: directory.appending(path: "\(name).diff.png")) }
    }

    private static let cachedXcodeVersion = xcodeVersionFromTool()
    static func xcodeVersion() -> String { cachedXcodeVersion }

    /// `xcodebuild -version` on one line.
    private static func xcodeVersionFromTool() -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["xcodebuild", "-version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "unknown" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).joined(separator: " ")
        return process.terminationStatus == 0 && !text.isEmpty ? text : "unknown"
    }

    // MARK: Pixels

    /// RGBA, 8 bits per channel, premultiplied, sRGB: one layout for the rendering and the reference alike.
    struct Image {
        let width: Int
        let height: Int
        let pixels: [UInt8]

        init(_ cgImage: CGImage) {
            let (width, height) = (cgImage.width, cgImage.height)
            var buffer = [UInt8](repeating: 0, count: width * height * 4)
            buffer.withUnsafeMutableBytes { raw in
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            self.init(width: width, height: height, pixels: buffer)
        }

        init?(png data: Data) {
            guard let cgImage = NSBitmapImageRep(data: data)?.cgImage else { return nil }
            self.init(cgImage)
        }

        init(width: Int, height: Int, pixels: [UInt8]) {
            self.width = width
            self.height = height
            self.pixels = pixels
        }

        var cgImage: CGImage {
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)!
        }

        func png() throws -> Data {
            guard let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return data
        }

        func distinctColors(atLeast count: Int) -> Bool {
            pixels.withUnsafeBytes { raw in
                let words = raw.bindMemory(to: UInt32.self)
                var seen = Set<UInt32>()
                for word in words {
                    seen.insert(word)
                    if seen.count >= count { return true }
                }
                return false
            }
        }

        /// Whether a pixel differs from `other`'s at `index` (a byte offset) by more than `tolerance` in a channel.
        private static func differs(
            _ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>, at index: Int, tolerance: Int
        ) -> Bool {
            abs(Int(a[index]) - Int(b[index])) > tolerance || abs(Int(a[index + 1]) - Int(b[index + 1])) > tolerance
                || abs(Int(a[index + 2]) - Int(b[index + 2])) > tolerance
                || abs(Int(a[index + 3]) - Int(b[index + 3])) > tolerance
        }

        /// The share of pixels with a channel off by more than `tolerance`; counting stops past `stopAbove`.
        func differingShare(from other: Image, tolerance: Int, stopAbove: Double = 1) -> Double {
            if pixels == other.pixels { return 0 }
            let limit = Int(stopAbove * Double(width * height))
            var differing = 0
            pixels.withUnsafeBufferPointer { a in
                other.pixels.withUnsafeBufferPointer { b in
                    var index = 0
                    while index < a.count, differing <= limit {
                        if Self.differs(a, b, at: index, tolerance: tolerance) { differing += 1 }
                        index += 4
                    }
                }
            }
            return Double(differing) / Double(width * height)
        }

        /// Red where the pixels differ, a faint copy of `self` elsewhere.
        func diff(from other: Image, tolerance: Int) -> Image {
            var diff = [UInt8](repeating: 255, count: pixels.count)
            pixels.withUnsafeBufferPointer { a in
                other.pixels.withUnsafeBufferPointer { b in
                    for index in stride(from: 0, to: a.count, by: 4) {
                        if Self.differs(a, b, at: index, tolerance: tolerance) {
                            (diff[index + 1], diff[index + 2]) = (0, 0)
                        } else {
                            let gray = UInt8((Int(a[index]) + Int(a[index + 1]) + Int(a[index + 2])) / 12)
                            (diff[index], diff[index + 1], diff[index + 2]) = (gray, gray, gray)
                        }
                    }
                }
            }
            return Image(width: width, height: height, pixels: diff)
        }
    }
}

/// Never key or main, so controls always draw in the inactive look, and always at scale 2, whatever screen the
/// window lands on (a 1x display or a headless CI runner would otherwise upscale blurry layers).
private final class SnapshotWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var backingScaleFactor: CGFloat { CGFloat(Snapshot.scale) }
}
