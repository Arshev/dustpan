import Foundation
import Testing

@testable import DustpanCore

private func body(tag: String, url: String? = nil, prerelease: Bool = false, draft: Bool = false) -> Data {
    var object: [String: Any] = ["tag_name": tag, "prerelease": prerelease, "draft": draft, "assets": [Any]()]
    if let url { object["html_url"] = url }
    return try! JSONSerialization.data(withJSONObject: object)
}

private let fallbackPage = URL(string: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0")!

@Suite struct UpdateCheckTests {
    @Test func parsesTagsAndBundleVersions() {
        #expect(ReleaseVersion(tag: "v0.2.0") == ReleaseVersion("0.2.0"))
        #expect(ReleaseVersion(tag: "v10.0.1")?.description == "10.0.1")
        #expect(ReleaseVersion("0.1.0")! < ReleaseVersion("0.1.1")!)
        #expect(ReleaseVersion("0.9.9")! < ReleaseVersion("0.10.0")!)
        #expect(ReleaseVersion("1.0.0")! > ReleaseVersion("0.99.99")!)
    }

    @Test(arguments: ["v0.2.0-beta.1", "0.2.0", "v0.2", "v1.2.3.4", "V0.2.0", " v0.2.0", "v0.2.0 ",
                      "v-1.0.0", "v+1.0.0", "v99999999999999999999.0.0", "v٠.٢.٠", ""])
    func tagsOutsideTheFormatAreNotNewer(_ tag: String) throws {
        #expect(ReleaseVersion(tag: tag) == nil)
        #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: tag), current: ReleaseVersion("0.1.0")!) == nil)
    }

    @Test func newerReleaseIsFound() throws {
        let found = try UpdateCheck.newerRelease(
            status: 200, body: body(tag: "v0.2.0", url: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0"),
            current: ReleaseVersion("0.1.0")!)
        #expect(found == LatestRelease(version: ReleaseVersion("0.2.0")!, page: fallbackPage))
    }

    @Test func sameOrOlderIsNotNewer() throws {
        let current = ReleaseVersion("0.2.0")!
        #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0"), current: current) == nil)
        #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.1.9"), current: current) == nil)
    }

    @Test func prereleaseIsNotNewer() throws {
        let current = ReleaseVersion("0.1.0")!
        #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0", prerelease: true), current: current) == nil)
        #expect(try UpdateCheck.newerRelease(status: 200, body: body(tag: "v0.2.0", draft: true), current: current) == nil)
    }

    @Test(arguments: ["http://github.com/Arshev/dustpan/releases/tag/v0.2.0",
                      "https://github.com.evil.example/Arshev/dustpan/releases/tag/v0.2.0",
                      "https://github.com@evil.example/Arshev/dustpan/releases/tag/v0.2.0",
                      "https://user@github.com/Arshev/dustpan/releases/tag/v0.2.0",
                      "https://github.com:8443/Arshev/dustpan/releases/tag/v0.2.0",
                      "https://github.com/Someone/dustpan/releases/tag/v0.2.0",
                      "https://github.com/Arshev/dustpan/releases",
                      "https://github.com/Arshev/dustpan/../evil/releases/x",
                      "https://github.com/Arshev/dustpan/releases/../../evil",
                      "javascript:alert(1)", "not a url"])
    func untrustedPagesFallBack(_ link: String) throws {
        let found = try UpdateCheck.newerRelease(
            status: 200, body: body(tag: "v0.2.0", url: link), current: ReleaseVersion("0.1.0")!)
        #expect(found?.page == fallbackPage)
    }

    @Test func missingPageFallsBack() throws {
        let found = try UpdateCheck.newerRelease(
            status: 200, body: Data(#"{"tag_name": "v0.2.0"}"#.utf8), current: ReleaseVersion("0.1.0")!)
        #expect(found?.page == fallbackPage)
    }

    @Test func trustedPageIsKept() throws {
        let link = "https://GitHub.com/Arshev/dustpan/releases/tag/v0.2.0"
        let found = try UpdateCheck.newerRelease(
            status: 200, body: body(tag: "v0.2.0", url: link), current: ReleaseVersion("0.1.0")!)
        #expect(found?.page == URL(string: link)!)
        #expect(UpdateCheck.isTrustedReleasePage(URL(string: link)!))
        #expect(UpdateCheck.releasePage(for: ReleaseVersion("0.2.0")!) == fallbackPage)
    }

    @Test func failures() {
        let current = ReleaseVersion("0.1.0")!
        #expect(throws: UpdateCheckFailure.httpStatus(403)) {
            try UpdateCheck.newerRelease(status: 403, body: body(tag: "v0.2.0"), current: current)
        }
        #expect(throws: UpdateCheckFailure.unreadable) {
            try UpdateCheck.newerRelease(status: 200, body: Data("<html>".utf8), current: current)
        }
        #expect(throws: UpdateCheckFailure.unreadable) {
            try UpdateCheck.newerRelease(status: 200, body: Data(#"{"tag_name": 2}"#.utf8), current: current)
        }
        #expect(throws: UpdateCheckFailure.unreadable) {
            try UpdateCheck.newerRelease(status: 200, body: Data("[]".utf8), current: current)
        }
    }

    @Test func requestCarriesOnlyWhatTheSpecAllows() {
        let request = UpdateCheck.request(appVersion: "0.1.0")
        #expect(request.url == URL(string: "https://api.github.com/repos/Arshev/dustpan/releases/latest")!)
        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 10)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.allHTTPHeaderFields == [
            "Accept": "application/vnd.github+json", "Accept-Language": "en", "User-Agent": "dustpan/0.1.0",
        ])
        #expect(request.httpShouldHandleCookies == false)
    }

    @Test func automaticCheckTiming() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        #expect(UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: nil, now: now))
        #expect(!UpdateCheck.isAutomaticCheckDue(enabled: false, lastSuccess: nil, now: now))
        #expect(!UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(-23 * 3600), now: now))
        #expect(!UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(-24 * 3600), now: now))
        #expect(UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(-24 * 3600 - 1), now: now))
    }

    @Test func futureLastCheckIsDue() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        #expect(UpdateCheck.isAutomaticCheckDue(enabled: true, lastSuccess: now.addingTimeInterval(3600), now: now))
    }

    @Test func bannerRule() {
        let v2 = ReleaseVersion("0.2.0")!, v3 = ReleaseVersion("0.3.0")!
        #expect(!UpdateCheck.shouldShowBanner(found: nil, hidden: nil))
        #expect(UpdateCheck.shouldShowBanner(found: v2, hidden: nil))
        #expect(!UpdateCheck.shouldShowBanner(found: v2, hidden: v2))
        #expect(UpdateCheck.shouldShowBanner(found: v3, hidden: v2))
        #expect(!UpdateCheck.shouldShowBanner(found: v2, hidden: v3))
    }
}
