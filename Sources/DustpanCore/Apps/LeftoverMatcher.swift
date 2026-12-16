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
    /// the ones left out of the list. `otherIDs`: bundle identifiers and embedded identifiers of all OTHER
    /// applications (an identifier shared with one is not preselected). An embedded identifier outside the app's own
    /// namespace is never preselected either. Ordered by `relativePath`, without repeats.
    public static func candidates(
        for app: AppBundleInfo, in listing: LibraryListing, otherNames: Set<String>, otherIDs: Set<String>
    ) -> [LeftoverCandidate] {
        let identifiers = Set(([app.bundleID].compactMap { $0 } + app.embeddedIDs).filter(usableIdentifier).map(apfsFolded))
        // Owned: the bundle identifier and embedded identifiers in its namespace (`I.share` of `I`). Another embedded
        // identifier (a vendor's shared helper, a framework) may be anyone's: shown, never chosen by itself.
        var owned = Set<String>()
        if let bundleID = app.bundleID, usableIdentifier(bundleID) {
            let own = apfsFolded(bundleID)
            owned = identifiers.filter { $0 == own || $0.hasPrefix(own + ".") }
        }
        let names = Set([app.fileName, app.bundleName].compactMap { $0 }
            .filter { usable($0) && $0.count >= minimumNameLength }.map(apfsFolded))
        let others = Set(otherNames.map(apfsFolded))
        let otherIdentifiers = Set(otherIDs.map(apfsFolded))

        var found: [String: LeftoverCandidate] = [:]
        func add(_ candidate: LeftoverCandidate) {
            if found[candidate.relativePath] == nil { found[candidate.relativePath] = candidate }
        }

        // Identifiers first: an entry matched both ways is one candidate, marked by the identifier.
        for folder in folders {
            for entry in listing.entries[folder] ?? [] {
                let key = apfsFolded(entry)
                let matched = identifiers.filter { matches(folder: folder, entry: entry, key: key, identifier: $0) }
                guard !matched.isEmpty else { continue }
                let shared = folder == "Group Containers" || folder == "LaunchAgents"
                // Ours only through an owned identifier that no other app also claims.
                let foreign = matched.subtracting(otherIdentifiers).isDisjoint(with: owned)
                var badges = Set<LeftoverBadge>()
                if shared { badges.insert(.mayBeShared) }
                if foreign { badges.insert(.mayBelongToAnotherApp) }
                add(
                    LeftoverCandidate(
                        relativePath: folder + "/" + entry, preselected: !shared && !foreign, badges: badges))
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
                        badges: claimed ? [.mayBelongToAnotherApp] : []))
            }
        }
        return found.values.sorted { $0.relativePath < $1.relativePath }
    }

    /// Empty, hidden and path-like names never count: `AppBundleReader` takes helper file names verbatim.
    private static func usable(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
    }

    /// An identifier has at least two non-empty dot-separated segments: `sample` or `a..b` are too loose.
    private static func usableIdentifier(_ id: String) -> Bool {
        usable(id) && id.split(separator: ".", omittingEmptySubsequences: false).count >= 2
            && !id.split(separator: ".", omittingEmptySubsequences: false).contains("")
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
            guard key.hasPrefix(head), key.hasSuffix(tail), key.count > head.count + tail.count else { return false }
            // Exactly one host segment: `I.pro.<host>.plist` belongs to the identifier `I.pro`.
            return !key.dropFirst(head.count).dropLast(tail.count).contains(".")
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
