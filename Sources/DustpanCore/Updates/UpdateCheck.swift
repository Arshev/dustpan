import Foundation

/// A release version `X.Y.Z`: ASCII digits only, compared numerically.
public struct ReleaseVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int, minor: Int, patch: Int

    /// Exactly `vX.Y.Z`; anything else (suffixes, other case, whitespace, non-ASCII digits, overflow) is nil.
    public init?(tag: String) {
        guard tag.hasPrefix("v") else { return nil }
        self.init(String(tag.dropFirst()))
    }

    /// Exactly `X.Y.Z` (CFBundleShortVersionString, stored values).
    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let number = Int(part) else {
                return nil
            }
            numbers.append(number)
        }
        (major, minor, patch) = (numbers[0], numbers[1], numbers[2])
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (a: ReleaseVersion, b: ReleaseVersion) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

public struct LatestRelease: Equatable, Sendable {
    public let version: ReleaseVersion
    public let page: URL

    public init(version: ReleaseVersion, page: URL) {
        self.version = version
        self.page = page
    }
}

public enum UpdateCheckFailure: Error, Equatable, Sendable {
    case httpStatus(Int), unreadable
}

/// Pure update-check logic. Builds the request but never sends it: DustpanCore does not touch the network.
public enum UpdateCheck {
    public static let latestReleaseAPI = URL(string: "https://api.github.com/repos/Arshev/dustpan/releases/latest")!
    public static let interval: TimeInterval = 24 * 60 * 60

    public static func request(appVersion: String) -> URLRequest {
        var request = URLRequest(url: latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Fixed on purpose: otherwise CFNetwork adds the user's preferred languages on the wire.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.setValue("dustpan/\(appVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// nil: nothing newer (including tags outside vX.Y.Z, drafts, prereleases).
    public static func newerRelease(status: Int, body: Data, current: ReleaseVersion) throws(UpdateCheckFailure)
        -> LatestRelease?
    {
        guard status == 200 else { throw .httpStatus(status) }
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            let tag = object["tag_name"] as? String
        else { throw .unreadable }
        if object["prerelease"] as? Bool == true || object["draft"] as? Bool == true { return nil }
        guard let version = ReleaseVersion(tag: tag), version > current else { return nil }
        var page = releasePage(for: version)
        if let link = (object["html_url"] as? String).flatMap({ URL(string: $0) }), isTrustedReleasePage(link) {
            page = link
        }
        return LatestRelease(version: version, page: page)
    }

    /// Only an https page of this project's releases on github.com, with no credentials, port or `..` segment.
    public static func isTrustedReleasePage(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme == "https", parts.host?.lowercased() == "github.com",
            parts.user == nil, parts.password == nil, parts.port == nil
        else { return false }
        return !parts.path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
            && parts.path.hasPrefix("/Arshev/dustpan/releases/")
    }

    public static func releasePage(for version: ReleaseVersion) -> URL {
        URL(string: "https://github.com/Arshev/dustpan/releases/tag/v\(version)")!
    }

    /// Due when enabled and the last success is missing, more than `interval` ago, or in the future.
    public static func isAutomaticCheckDue(enabled: Bool, lastSuccess: Date?, now: Date) -> Bool {
        guard enabled else { return false }
        guard let lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) > interval || lastSuccess > now
    }

    public static func shouldShowBanner(found: ReleaseVersion?, hidden: ReleaseVersion?) -> Bool {
        guard let found else { return false }
        return hidden.map { found > $0 } ?? true
    }
}
