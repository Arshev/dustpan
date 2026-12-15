import Foundation

public enum DatabaseLinkStatus: Equatable, Sendable {
    case system
    /// The project's own database without a suffix (`api_test`, `api_test2`).
    case projectBase
    /// Ascending; more than one owner means the link is ambiguous.
    case linked([DatabaseOwner])
    /// A known prefix, a suffix with a digit, and no reading of the suffix matched a live owner.
    case orphan
    /// No naming convention found, or the list of worktrees is incomplete.
    case unlinked
}

public enum NameTokens {
    /// Lowercased pieces split at `-`, `/`, `_` and `.`; empty pieces are dropped.
    public static func tokens(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { "-/_.".contains($0) }).map(String.init)
    }
}

/// Decides, from a database name alone, which worktree or branch it belongs to. Pure.
///
/// A database `D` (tokens) is split at every point `i`: prefix `D[0..<i]`, suffix `S = D[i...]` joined without
/// separators. The suffix is compared with the keys of every owner (see `keys`) under its readings (see
/// `readings`). Any match links the database. The rule errs toward `linked`/`unlinked`, never toward `orphan`:
/// an orphan needs a known prefix, a suffix with a digit, a complete inventory and no match for any reading.
public struct DatabaseNameMatcher: Sendable {
    private let owners: [(owner: DatabaseOwner, keys: Set<String>)]
    private let inventoryComplete: Bool
    public let knownPrefixes: [[String]]

    public init(inventories: [RepoInventory], databaseNames: [String], inventoryComplete: Bool) {
        let owners = Set(inventories.flatMap(\.owners)).sorted().map { (owner: $0, keys: Self.keys(of: $0)) }
        self.owners = owners
        self.inventoryComplete = inventoryComplete
        var prefixes = Set<[String]>()
        for name in databaseNames {
            let tokens = NameTokens.tokens(name)
            guard tokens.count >= 2 else { continue }
            for i in 1..<tokens.count {
                let readings = Self.readings(of: tokens[i...].joined())
                if owners.contains(where: { !$0.keys.isDisjoint(with: readings) }) {
                    prefixes.insert(Array(tokens[0..<i]))
                }
            }
        }
        knownPrefixes = prefixes.sorted { $0.joined(separator: "\u{0}") < $1.joined(separator: "\u{0}") }
    }

    public func status(of name: String, isTemplate: Bool, allowsConnections: Bool) -> DatabaseLinkStatus {
        if isTemplate || !allowsConnections || ["postgres", "template0", "template1"].contains(name) {
            return .system
        }
        let tokens = NameTokens.tokens(name)
        if knownPrefixes.contains(where: { isProjectBase(tokens, prefix: $0) }) { return .projectBase }
        guard tokens.count >= 2 else { return .unlinked }
        var linked = Set<DatabaseOwner>()
        for i in 1..<tokens.count {
            let readings = Self.readings(of: tokens[i...].joined())
            for entry in owners where !entry.keys.isDisjoint(with: readings) { linked.insert(entry.owner) }
        }
        if !linked.isEmpty { return .linked(linked.sorted()) }
        if inventoryComplete,
            knownPrefixes.contains(where: { prefix in
                prefix.count < tokens.count && Array(tokens[0..<prefix.count]) == prefix
                    && tokens[prefix.count...].joined().contains(where: \.isASCIIDigit)
            })
        {
            return .orphan
        }
        return .unlinked
    }

    /// `D == P`, or the same pieces with a worker number (2...99) appended to the last one.
    private func isProjectBase(_ tokens: [String], prefix: [String]) -> Bool {
        if tokens == prefix { return true }
        guard tokens.count == prefix.count, let last = prefix.last, tokens.dropLast() == prefix.dropLast(),
            let tail = tokens.last, tail.hasPrefix(last)
        else { return false }
        return Self.workerNumber(String(tail.dropFirst(last.count))) != nil
    }

    /// Joins of consecutive pieces of the branch name and of the worktree directory name that contain a digit.
    private static func keys(of owner: DatabaseOwner) -> Set<String> {
        var sources: [String] = []
        if let branch = owner.branch { sources.append(branch) }
        if let last = owner.worktreePath?.lastPathComponent { sources.append(last) }
        var keys = Set<String>()
        for source in sources {
            let tokens = NameTokens.tokens(source)
            for a in tokens.indices {
                var joined = ""
                for b in a..<tokens.count {
                    joined += tokens[b]
                    if joined.contains(where: \.isASCIIDigit) { keys.insert(joined) }
                }
            }
        }
        return keys
    }

    /// The suffix itself, and the suffix without a `parallel_tests` worker number (1-2 trailing digits, 2...99, no
    /// leading zero) when what remains is not empty and still has a digit.
    private static func readings(of suffix: String) -> Set<String> {
        var readings: Set<String> = [suffix]
        for k in 1...2 where suffix.count > k {
            let number = String(suffix.suffix(k))
            let rest = String(suffix.dropLast(k))
            if workerNumber(number) != nil, rest.contains(where: \.isASCIIDigit) { readings.insert(rest) }
        }
        return readings
    }

    /// 2...99 written without a leading zero.
    private static func workerNumber(_ s: String) -> Int? {
        guard (1...2).contains(s.count), s.allSatisfy(\.isASCIIDigit), s.first != "0",
            let value = Int(s), (2...99).contains(value)
        else { return nil }
        return value
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
