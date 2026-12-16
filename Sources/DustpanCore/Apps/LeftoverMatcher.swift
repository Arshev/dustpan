import Foundation

/// A folder entry of `~/Library` that may be a leftover of an application.
public struct LeftoverCandidate: Equatable, Sendable {
    /// From `~/Library`: "Caches/com.example.sample".
    public var relativePath: String
    public var preselected: Bool
    public var badges: Set<LeftoverBadge>

    public init(relativePath: String, preselected: Bool, badges: Set<LeftoverBadge> = []) {
        self.relativePath = relativePath
        self.preselected = preselected
        self.badges = badges
    }
}

public struct LibraryListing: Sendable {
    /// Entry names (not recursive) of the `~/Library` folders the matcher reads, keyed by the folder path
    /// ("Caches", "Preferences/ByHost", …); a missing folder is an empty list.
    public var entries: [String: [String]]

    public init(entries: [String: [String]]) { self.entries = entries }
}

/// Matches the entries of `~/Library` to an application by exact identifiers and names (rulings 4-6).
public enum LeftoverMatcher {
    /// The folders `candidates` reads: the keys a `LibraryListing` has to carry.
    public static let folders: [String] = [
        "Application Support", "Caches", "Logs", "HTTPStorages", "WebKit", "Cookies", "Containers",
        "Application Scripts", "Preferences", "Preferences/ByHost", "Saved Application State", "Group Containers",
        "LaunchAgents",
    ]

    private static let nameFolders = ["Application Support", "Caches", "Logs"]
    private static let minimumNameLength = 3

    /// `otherNames`: names (file without `.app`, and `CFBundleName`) of all OTHER applications, including
    /// the ones left out of the list. Ordered by `relativePath`, without repeats.
    public static func candidates(
        for app: AppBundleInfo, in listing: LibraryListing, otherNames: Set<String>
    ) -> [LeftoverCandidate] {
        let identifiers = Set(([app.bundleID].compactMap { $0 } + app.embeddedIDs).filter(usable).map(apfsFolded))
        let names = Set([app.fileName, app.bundleName].compactMap { $0 }
            .filter { usable($0) && $0.count >= minimumNameLength }.map(apfsFolded))
        let others = Set(otherNames.map(apfsFolded))

        var found: [String: LeftoverCandidate] = [:]
        func add(_ candidate: LeftoverCandidate) {
            if found[candidate.relativePath] == nil { found[candidate.relativePath] = candidate }
        }

        // Identifiers first: an entry matched both ways is one candidate, marked by the identifier.
        for folder in folders {
            for entry in listing.entries[folder] ?? [] {
                let key = apfsFolded(entry)
                guard identifiers.contains(where: { matches(folder: folder, entry: entry, key: key, identifier: $0) })
                else { continue }
                let shared = folder == "Group Containers" || folder == "LaunchAgents"
                add(
                    LeftoverCandidate(
                        relativePath: folder + "/" + entry, preselected: !shared,
                        badges: shared ? [.mayBeShared] : []))
            }
        }
        for folder in nameFolders {
            for entry in listing.entries[folder] ?? [] {
                let key = apfsFolded(entry)
                guard names.contains(key) else { continue }
                let claimed = others.contains(key)
                add(
                    LeftoverCandidate(
                        relativePath: folder + "/" + entry, preselected: !claimed,
                        badges: claimed ? [.nameMayBelongToAnotherApp] : []))
            }
        }
        return found.values.sorted { $0.relativePath < $1.relativePath }
    }

    /// Empty, hidden and path-like names never count: `AppBundleReader` takes helper file names verbatim.
    private static func usable(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
    }

    /// `identifier` is already folded; `key` is the folded entry.
    private static func matches(folder: String, entry: String, key: String, identifier: String) -> Bool {
        switch folder {
        case "Application Support", "Caches", "Logs", "WebKit", "Containers", "Application Scripts":
            return key == identifier
        case "HTTPStorages": return key == identifier || key == identifier + ".binarycookies"
        case "Cookies": return key == identifier + ".binarycookies"
        case "Preferences": return key == identifier + ".plist"
        case "Preferences/ByHost":
            let head = identifier + ".", tail = ".plist"
            return key.hasPrefix(head) && key.hasSuffix(tail) && key.count > head.count + tail.count
        case "Saved Application State": return key == identifier + ".savedstate"
        case "LaunchAgents": return key == identifier + ".plist"
        case "Group Containers":
            if key == "group." + identifier { return true }
            let scalars = Array(entry.unicodeScalars)
            guard scalars.count > 11, scalars[10] == "." else { return false }
            let isTeamID = scalars[0..<10].allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
            return isTeamID && apfsFolded(String(String.UnicodeScalarView(scalars[11...]))) == identifier
        default: return false
        }
    }
}
