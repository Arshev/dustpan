import Foundation

/// Builds synthetic `.app` packages in a temporary folder. Never touches real applications.
enum AppFixture {
    /// Writes an XML property list with `entries` to `url` (parents are created).
    static func writePlist(_ entries: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
        try data.write(to: url)
    }

    /// A synthetic package `fileName.app` in `folder`. `plugins` and `xpc` are bundle identifiers of embedded
    /// bundles (`PlugIns/<id>.appex`, `XPCServices/<id>.xpc`), `loginItems` those of `Library/LoginItems/<id>.app`;
    /// `launchServices` are plain helper files in `Library/LaunchServices`. `payloadBytes` of filler go to
    /// `Contents/MacOS/payload`.
    @discardableResult
    static func makeApp(
        in folder: URL, fileName: String, bundleID: String?, name: String?, version: String?,
        plugins: [String] = [], loginItems: [String] = [], launchServices: [String] = [], xpc: [String] = [],
        payloadBytes: Int = 0
    ) throws -> URL {
        let app = folder.appending(path: fileName + ".app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        var entries: [String: Any] = [:]
        if let bundleID { entries["CFBundleIdentifier"] = bundleID }
        if let name { entries["CFBundleName"] = name }
        if let version { entries["CFBundleShortVersionString"] = version }
        try writePlist(entries, to: contents.appending(path: "Info.plist"))
        for id in plugins {
            try embedded(id, at: contents.appending(path: "PlugIns/\(id).appex", directoryHint: .isDirectory))
        }
        for id in loginItems {
            try embedded(
                id, at: contents.appending(path: "Library/LoginItems/\(id).app", directoryHint: .isDirectory))
        }
        for id in xpc {
            try embedded(id, at: contents.appending(path: "XPCServices/\(id).xpc", directoryHint: .isDirectory))
        }
        for id in launchServices {
            let file = contents.appending(path: "Library/LaunchServices/\(id)")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        if payloadBytes > 0 {
            let payload = contents.appending(path: "MacOS/payload")
            try FileManager.default.createDirectory(
                at: payload.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: payloadBytes).write(to: payload)
        }
        return app
    }

    private static func embedded(_ id: String, at bundle: URL) throws {
        // Both `Contents/Info.plist` (apps, login items) and a flat `Info.plist` never coexist in real bundles; the
        // reader looks at `Contents/Info.plist` first, so the fixture writes that.
        try writePlist(["CFBundleIdentifier": id], to: bundle.appending(path: "Contents/Info.plist"))
    }
}
