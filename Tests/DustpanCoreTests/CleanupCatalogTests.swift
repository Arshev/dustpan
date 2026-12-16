import Foundation
import Testing

@testable import DustpanCore

private func rules(_ group: FileGroup) -> [HomeRule] {
    CleanupCatalog.homeRules.filter { $0.group == group }
}

private func exactPaths() -> [String] {
    CleanupCatalog.homeRules.compactMap { rule in
        if case .exact(let path) = rule.kind { return path }
        return nil
    }
}

@Suite struct CleanupCatalogTests {
    /// Trashing a child of a `children` rule must never take an exact item with it.
    @Test func noExactPathLiesBelowAChildOfAChildrenRule() {
        let folders = CleanupCatalog.homeRules.compactMap { rule -> String? in
            if case .children(let path) = rule.kind { return path }
            return nil
        }
        for exact in exactPaths() {
            for folder in folders where exact.hasPrefix(folder + "/") {
                let rest = exact.dropFirst(folder.count + 1)
                #expect(!rest.contains("/"), "\(exact) lies below a child of \(folder)")
            }
        }
    }


    @Test func catalogPinsSpecValues() {
        #expect(rules(.xcodeDerivedData).map(\.preselect) == [.always])
        #expect(rules(.xcodeDerivedData).map(\.kind) == [.exact("Library/Developer/Xcode/DerivedData")])
        #expect(rules(.xcodeArchives).map(\.preselect) == [.never])
        #expect(rules(.xcodeArchives).map(\.kind) == [.exact("Library/Developer/Xcode/Archives")])

        let support = rules(.xcodeDeviceSupport)
        #expect(
            support.map(\.kind) == [
                .children("Library/Developer/Xcode/iOS DeviceSupport"),
                .children("Library/Developer/Xcode/watchOS DeviceSupport"),
                .children("Library/Developer/Xcode/tvOS DeviceSupport"),
                .children("Library/Developer/Xcode/visionOS DeviceSupport"),
            ])
        #expect(support.allSatisfy { $0.preselect == .never })

        #expect(rules(.logs).map(\.preselect) == [.olderThan(days: 14)])
        #expect(rules(.logs).map(\.kind) == [.children("Library/Logs")])
        #expect(rules(.installers).map(\.preselect) == [.olderThan(days: 14)])
        #expect(rules(.installers).map(\.kind) == [.installers])
        #expect(rules(.containerCaches).map(\.kind) == [.containerCaches])
        #expect(rules(.containerCaches).map(\.preselect) == [.always])
        #expect(rules(.appCaches).map(\.kind) == [.children("Library/Caches")])
        #expect(rules(.appCaches).map(\.preselect) == [.exceptPrefix("com.apple.")])
        #expect(
            rules(.appCaches).map(\.system) == [
                ["CloudKit", "GeoServices", "GameKit", "PassKit", "FamilyCircle", "TemporaryItems", "Metadata", "SiriTTS"]
            ])

        let user = rules(.userCaches)
        #expect(user.count == 1)
        #expect(user[0].kind == .children(".cache"))
        // Browsers of test runners are not recreated by themselves: not preselected, "apps need it".
        #expect(
            user[0].preselect
                == .allowlist(["uv", "pip", "pre-commit", "node", "node-gyp", "rubocop_cache", "selenium", "gh"]))
        #expect(user[0].keepsAppsWorking.contains("huggingface"))
        #expect(user[0].keepsAppsWorking.contains("codex-runtimes"))
        #expect(
            user[0].keepsAppsWorking == [
                "huggingface", "codex-runtimes", "torch", "whisper", "lm-studio", "ollama", "ms-playwright", "puppeteer",
            ])

        #expect(!exactPaths().contains(".cache/huggingface"))

        let packages = rules(.packageCaches)
        let playwright = packages.filter { $0.kind == .exact("Library/Caches/ms-playwright") }
        #expect(playwright.map(\.preselect) == [.never])
        #expect(playwright.map(\.keepsAppsWorking) == [["ms-playwright"]])
        #expect(packages.allSatisfy { $0.preselect == .always || $0.kind == .exact("Library/Caches/ms-playwright") })
        #expect(packages.contains { $0.kind == .children(".npm/_npx") })
        let expectedExact: Set<String> = [
            ".npm/_cacache", "Library/Caches/Yarn", "Library/pnpm/store", "Library/Caches/Homebrew",
            ".gradle/caches", "Library/Caches/CocoaPods", "Library/Caches/pip", ".cache/pip", ".cache/uv",
            ".bun/install/cache", ".bundle/cache", "go/pkg/mod", ".cargo/registry/cache",
            "Library/Caches/ms-playwright", "Library/Caches/node-gyp",
        ]
        let packageExact = packages.compactMap { rule -> String? in
            if case .exact(let path) = rule.kind { return path }
            return nil
        }
        #expect(Set(packageExact) == expectedExact)
    }

    @Test func everyGroupHasASection() {
        let junk: Set<FileGroup> = [.appCaches, .containerCaches, .userCaches, .logs, .installers]
        for group in FileGroup.allCases where group != .appLeftovers {
            #expect(group.section == (junk.contains(group) ? .junk : .developer), "\(group)")
        }
        #expect(FileGroup.appLeftovers.section == .apps)
        #expect(FileGroup.allCases.count == 15)
        for group in [FileGroup.appCaches, .containerCaches, .userCaches, .logs, .installers] {
            #expect(group.section == .junk)
        }
        for group in [
            FileGroup.xcodeDerivedData, .xcodeArchives, .xcodeDeviceSupport, .simulators, .packageCaches,
            .projectDependencies, .projectJunk, .projectLogs, .docker,
        ] {
            #expect(group.section == .developer)
        }
    }

    @Test func exactPathsAreUnique() {
        let paths = exactPaths()
        #expect(Set(paths).count == paths.count)
        for path in paths {
            for other in paths where other != path {
                #expect(!path.hasPrefix(other + "/"), "\(path) lies under \(other)")
            }
        }
    }

    @Test func memberwiseInitsAreUsable() {
        let item = FileItem(
            id: URL(fileURLWithPath: "/tmp/a"), group: .logs, title: "a", size: 1, action: .trash,
            allowedRoot: URL(fileURLWithPath: "/tmp"), badges: [.recent(days: 3)], selectable: true, preselected: false)
        let report = FileScanReport(items: [item])
        #expect(report.items == [item])
        #expect(!report.needsFullDiskAccess)
        #expect(report.skipped.isEmpty && report.docker == nil && report.missingTools.isEmpty)
        #expect(HomeRule(group: .logs, kind: .installers, preselect: .never).keepsAppsWorking.isEmpty)
    }
}
