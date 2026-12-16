import Foundation

/// Reads an application package: its own `Info.plist` and the identifiers of the bundles embedded in it.
/// Nothing is followed through a symlink.
public enum AppBundleReader {
    /// nil when `Contents/Info.plist` is missing, is not a regular file, or is not a dictionary.
    public static func read(_ app: URL) -> AppBundleInfo? {
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        guard let plist = readPlist(contents.appending(path: "Info.plist", directoryHint: .notDirectory)) else {
            return nil
        }
        let fileName = app.deletingPathExtension().lastPathComponent
        let bundleName = string(plist["CFBundleName"])
        let name = string(plist["CFBundleDisplayName"]) ?? bundleName ?? fileName
        return AppBundleInfo(
            bundleID: string(plist["CFBundleIdentifier"]), name: name, bundleName: bundleName, fileName: fileName,
            version: string(plist["CFBundleShortVersionString"]), embeddedIDs: embeddedIdentifiers(in: contents))
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    /// The plist when `url` is a regular file (lstat: a symlink is not) holding a dictionary.
    private static func readPlist(_ url: URL) -> [String: Any]? {
        guard isRegularFile(url), let data = try? Data(contentsOf: url),
            let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        else { return nil }
        return object as? [String: Any]
    }

    private static func isRegularFile(_ url: URL) -> Bool { mode(of: url) == S_IFREG }

    private static func mode(of url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private static func embeddedIdentifiers(in contents: URL) -> [String] {
        var found: [String] = []
        func add(_ id: String) { if !found.contains(id) { found.append(id) } }

        for (folder, ext) in [("PlugIns", "appex"), ("Library/LoginItems", "app"), ("XPCServices", "xpc")] {
            for bundle in children(of: contents.appending(path: folder, directoryHint: .isDirectory))
            where bundle.pathExtension == ext && mode(of: bundle) == S_IFDIR {
                let plist = readPlist(bundle.appending(path: "Contents/Info.plist", directoryHint: .notDirectory))
                if let id = string(plist?["CFBundleIdentifier"]) { add(id) }
            }
            // LaunchServices sits between LoginItems and XPCServices in the order of the walk.
            if folder == "Library/LoginItems" {
                for helper in children(of: contents.appending(path: "Library/LaunchServices", directoryHint: .isDirectory)) {
                    add(helper.lastPathComponent)
                }
            }
        }
        return found
    }

    /// Entries of a folder by name, so the order is the same on every run.
    private static func children(of folder: URL) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        else { return [] }
        return names.sorted().map { folder.appending(path: $0, directoryHint: .notDirectory) }
    }
}
