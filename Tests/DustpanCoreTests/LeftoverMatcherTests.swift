import Foundation
import Testing

@testable import DustpanCore

struct LeftoverMatcherTests {
    private let id = "com.example.sample"

    private func app(
        bundleID: String? = "com.example.sample", fileName: String = "Sample", bundleName: String? = nil,
        embedded: [String] = []
    ) -> AppBundleInfo {
        AppBundleInfo(
            bundleID: bundleID, name: fileName, bundleName: bundleName, fileName: fileName, embeddedIDs: embedded)
    }

    private func listing(_ entries: [String: [String]]) -> LibraryListing { LibraryListing(entries: entries) }

    private func paths(_ candidates: [LeftoverCandidate]) -> [String] { candidates.map(\.relativePath) }

    @Test func matchesEveryIdentifierLocation() {
        let l = listing([
            "Application Support": [id], "Caches": [id], "Logs": [id], "HTTPStorages": [id, id + ".binarycookies"],
            "WebKit": [id], "Cookies": [id + ".binarycookies"], "Containers": [id], "Application Scripts": [id],
            "Preferences": [id + ".plist"], "Preferences/ByHost": [id + ".0A1B2C3D.plist"],
            "Saved Application State": [id + ".savedState"],
        ])
        let result = LeftoverMatcher.candidates(for: app(), in: l, otherNames: [], otherIDs: [])
        #expect(
            paths(result) == [
                "Application Scripts/" + id, "Application Support/" + id, "Caches/" + id, "Containers/" + id,
                "Cookies/" + id + ".binarycookies", "HTTPStorages/" + id, "HTTPStorages/" + id + ".binarycookies",
                "Logs/" + id, "Preferences/ByHost/" + id + ".0A1B2C3D.plist", "Preferences/" + id + ".plist",
                "Saved Application State/" + id + ".savedState", "WebKit/" + id,
            ].sorted())
        #expect(result.allSatisfy { $0.preselected && $0.badges.isEmpty })
    }

    @Test func embeddedIdentifiersMatchToo() {
        let l = listing(["Containers": [id + ".share", "other"]])
        let result = LeftoverMatcher.candidates(for: app(embedded: [id + ".share"]), in: l, otherNames: [], otherIDs: [])
        #expect(paths(result) == ["Containers/" + id + ".share"])
        #expect(result[0].preselected)
    }

    @Test func prefixOfAnotherIdentifierDoesNotMatch() {
        let l = listing(["Caches": [id + ".pro"], "Preferences": [id + ".pro.plist"],
            "Preferences/ByHost": [id + ".pro.0A1B2C3D.plist"]])
        #expect(LeftoverMatcher.candidates(for: app(), in: l, otherNames: [], otherIDs: []).isEmpty)
    }

    @Test func caseAndNormalizationFolded() {
        let l = listing(["Caches": ["COM.Example.Sample"]])
        #expect(paths(LeftoverMatcher.candidates(for: app(), in: l, otherNames: [], otherIDs: [])) == ["Caches/COM.Example.Sample"])
        let nfc = "Caf\u{E9}", nfd = "Cafe\u{301}"
        let byName = listing(["Caches": [nfd]])
        #expect(
            paths(LeftoverMatcher.candidates(for: app(bundleID: nil, fileName: nfc), in: byName, otherNames: [], otherIDs: []))
                == ["Caches/" + nfd])
        let other = listing(["Caches": [nfc]])
        #expect(
            paths(LeftoverMatcher.candidates(for: app(bundleID: nil, fileName: nfd), in: other, otherNames: [], otherIDs: []))
                == ["Caches/" + nfc])
    }

    @Test func nameMatchesOnlyThreeFolders() {
        let l = listing([
            "Application Support": ["Sample"], "Caches": ["Sample"], "Logs": ["Sample"],
            "Preferences": ["Sample.plist"], "Containers": ["Sample"], "WebKit": ["Sample"],
        ])
        let result = LeftoverMatcher.candidates(for: app(bundleID: nil), in: l, otherNames: [], otherIDs: [])
        #expect(paths(result) == ["Application Support/Sample", "Caches/Sample", "Logs/Sample"])
        #expect(result.allSatisfy { $0.preselected && $0.badges.isEmpty })
    }

    @Test func nameClaimedByAnotherAppIsNotPreselected() {
        let l = listing(["Caches": ["Sample"]])
        let result = LeftoverMatcher.candidates(for: app(bundleID: nil), in: l, otherNames: ["sample"], otherIDs: [])
        #expect(paths(result) == ["Caches/Sample"])
        #expect(!result[0].preselected)
        #expect(result[0].badges == [.mayBelongToAnotherApp])
    }

    @Test func shortNameIsIgnored() {
        let l = listing(["Caches": ["Go"], "Application Support": ["Go"]])
        #expect(LeftoverMatcher.candidates(for: app(bundleID: nil, fileName: "Go"), in: l, otherNames: [], otherIDs: []).isEmpty)
    }

    @Test func bundleNameAlsoMatches() {
        let l = listing(["Logs": ["Sample Pro"]])
        let info = app(bundleID: nil, fileName: "Sample", bundleName: "Sample Pro")
        #expect(paths(LeftoverMatcher.candidates(for: info, in: l, otherNames: [], otherIDs: [])) == ["Logs/Sample Pro"])
    }

    @Test func groupContainersAndLaunchAgentsShownNotPreselected() {
        let l = listing([
            "Group Containers": ["ABCDE12345." + id, "group." + id, "abc." + id, "ABCDE1234." + id, "abcde12345." + id],
            "LaunchAgents": [id + ".plist"],
        ])
        let result = LeftoverMatcher.candidates(for: app(), in: l, otherNames: [], otherIDs: [])
        #expect(
            paths(result) == [
                "Group Containers/ABCDE12345." + id, "Group Containers/group." + id, "LaunchAgents/" + id + ".plist",
            ])
        #expect(result.allSatisfy { !$0.preselected && $0.badges == [.mayBeShared] })
    }

    @Test func noBundleIDGivesOnlyNameMatches() {
        let l = listing(["Caches": [id, "Sample"], "Preferences": [id + ".plist"]])
        let result = LeftoverMatcher.candidates(for: app(bundleID: nil), in: l, otherNames: [], otherIDs: [])
        #expect(paths(result) == ["Caches/Sample"])
    }

    @Test func sameEntryByIdAndNameIsOneCandidate() {
        let l = listing(["Caches": [id]])
        let result = LeftoverMatcher.candidates(
            for: app(bundleID: id, fileName: id), in: l, otherNames: [id], otherIDs: [])
        #expect(paths(result) == ["Caches/" + id])
        // Matched by identifier: no name-ownership doubt.
        #expect(result[0].preselected && result[0].badges.isEmpty)
    }

    @Test func hiddenOrPathLikeIdentifiersAreIgnored() {
        let l = listing(["Caches": [".DS_Store", "x", "..", ""], "Logs": [".DS_Store"]])
        let info = app(bundleID: nil, fileName: ".DS_Store", embedded: [".DS_Store", "../x", "", "a/b"])
        #expect(LeftoverMatcher.candidates(for: info, in: l, otherNames: [], otherIDs: []).isEmpty)
    }

    @Test func identifierClaimedByAnotherAppIsNotPreselected() {
        let l = listing(["Caches": ["com.example.shared.xpc", id]])
        let result = LeftoverMatcher.candidates(
            for: app(embedded: ["com.example.shared.xpc"]), in: l, otherNames: [], otherIDs: ["com.example.shared.xpc"])
        #expect(paths(result) == ["Caches/" + id, "Caches/com.example.shared.xpc"])
        #expect(result[0].preselected && result[0].badges.isEmpty)
        #expect(!result[1].preselected && result[1].badges == [.mayBelongToAnotherApp])
    }

    @Test func identifierWithoutDotIsIgnored() {
        let l = listing(["Caches": ["sample", ".x", "a..b", "a."]])
        let info = app(bundleID: "sample", fileName: "Go", embedded: [".x", "a..b", "a."])
        #expect(LeftoverMatcher.candidates(for: info, in: l, otherNames: [], otherIDs: []).isEmpty)
    }

    @Test func foldersAreTheKeysTheMatcherReads() {
        #expect(
            Set(LeftoverMatcher.folders) == [
                "Application Support", "Caches", "Logs", "HTTPStorages", "WebKit", "Cookies", "Containers",
                "Application Scripts", "Preferences", "Preferences/ByHost", "Saved Application State",
                "Group Containers", "LaunchAgents",
            ])
    }
}
