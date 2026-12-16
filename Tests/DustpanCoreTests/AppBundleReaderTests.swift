import Foundation
import Testing

@testable import DustpanCore

struct AppBundleReaderTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "dustpan-test-apps-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func readsIdentifierNameAndVersion() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try AppFixture.makeApp(
            in: dir, fileName: "Sample", bundleID: "com.example.sample", name: "Sample", version: "1.2")
        let info = try #require(AppBundleReader.read(app))
        #expect(info.bundleID == "com.example.sample")
        #expect(info.name == "Sample")
        #expect(info.bundleName == "Sample")
        #expect(info.fileName == "Sample")
        #expect(info.version == "1.2")
        #expect(info.embeddedIDs.isEmpty)
    }

    @Test func nameFallsBackToBundleNameThenFileName() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let display = dir.appending(path: "Shown.app/Contents/Info.plist")
        try AppFixture.writePlist(
            ["CFBundleIdentifier": "com.example.shown", "CFBundleDisplayName": "Display", "CFBundleName": "Bundle"],
            to: display)
        let shown = try #require(AppBundleReader.read(dir.appending(path: "Shown.app")))
        #expect(shown.name == "Display")
        #expect(shown.bundleName == "Bundle")

        let named = try AppFixture.makeApp(
            in: dir, fileName: "Folder", bundleID: "com.example.folder", name: "Bundle", version: nil)
        #expect(try #require(AppBundleReader.read(named)).name == "Bundle")

        let bare = try AppFixture.makeApp(
            in: dir, fileName: "Bare", bundleID: nil, name: nil, version: nil)
        let info = try #require(AppBundleReader.read(bare))
        #expect(info.name == "Bare")
        #expect(info.bundleID == nil)
        #expect(info.bundleName == nil)
        #expect(info.version == nil)
    }

    @Test func collectsEmbeddedIdentifiers() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try AppFixture.makeApp(
            in: dir, fileName: "Sample", bundleID: "com.example.sample", name: "Sample", version: "1.2",
            plugins: ["com.example.sample.share"], loginItems: ["com.example.sample.login"],
            launchServices: ["com.example.sample.helper"], xpc: ["com.example.sample.xpc", "com.example.sample.share"])
        let info = try #require(AppBundleReader.read(app))
        // Order of the walk: PlugIns, LoginItems, LaunchServices, XPCServices; no repeats.
        #expect(
            info.embeddedIDs == [
                "com.example.sample.share", "com.example.sample.login", "com.example.sample.helper",
                "com.example.sample.xpc",
            ])
    }

    @Test func missingOrBrokenInfoPlistGivesNil() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        // No Info.plist at all.
        let none = dir.appending(path: "None.app/Contents", directoryHint: .isDirectory)
        try fm.createDirectory(at: none, withIntermediateDirectories: true)
        #expect(AppBundleReader.read(dir.appending(path: "None.app")) == nil)
        // Not a dictionary.
        let array = dir.appending(path: "Array.app/Contents/Info.plist")
        try fm.createDirectory(at: array.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["a", "b"], format: .xml, options: 0).write(to: array)
        #expect(AppBundleReader.read(dir.appending(path: "Array.app")) == nil)
        // Info.plist is a symlink to a good plist.
        let real = dir.appending(path: "real.plist")
        try AppFixture.writePlist(["CFBundleIdentifier": "com.example.link"], to: real)
        let link = dir.appending(path: "Link.app/Contents/Info.plist")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(AppBundleReader.read(dir.appending(path: "Link.app")) == nil)
    }

    @Test func symlinkedPluginIsIgnored() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try AppFixture.makeApp(
            in: dir, fileName: "Sample", bundleID: "com.example.sample", name: "Sample", version: nil)
        let outside = dir.appending(path: "Outside.appex", directoryHint: .isDirectory)
        try AppFixture.writePlist(
            ["CFBundleIdentifier": "com.example.outside"], to: outside.appending(path: "Contents/Info.plist"))
        let plugins = app.appending(path: "Contents/PlugIns", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: plugins.appending(path: "x.appex"), withDestinationURL: outside)
        let info = try #require(AppBundleReader.read(app))
        #expect(info.embeddedIDs.isEmpty)
    }

    @Test func brokenEmbeddedPlistIsSkipped() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try AppFixture.makeApp(
            in: dir, fileName: "Sample", bundleID: "com.example.sample", name: "Sample", version: nil,
            plugins: ["com.example.sample.good"])
        let broken = app.appending(path: "Contents/PlugIns/broken.appex/Contents/Info.plist")
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: broken)
        let info = try #require(AppBundleReader.read(app))
        #expect(info.embeddedIDs == ["com.example.sample.good"])
    }
}
