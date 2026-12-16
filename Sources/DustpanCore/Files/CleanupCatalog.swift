import Foundation

public enum HomeRuleKind: Equatable, Sendable {
    /// A path from home; the whole folder is one item.
    case exact(String)
    /// Every child of the folder is an item.
    case children(String)
    /// `~/Library/Containers/*/Data/Library/Caches`, one item per container.
    case containerCaches
    /// `~/Downloads/*.dmg|*.pkg`.
    case installers
}

public enum PreselectPolicy: Equatable, Sendable {
    case always, never, olderThan(days: Int), allowlist(Set<String>), exceptPrefix(String)
}

public struct HomeRule: Equatable, Sendable {
    public var group: FileGroup
    public var kind: HomeRuleKind
    public var preselect: PreselectPolicy
    /// Child names that get `.keepsAppsWorking` and are never preselected.
    public var keepsAppsWorking: Set<String>
    /// Child names that get `.system` and are never preselected, whatever the policy.
    public var system: Set<String>

    public init(
        group: FileGroup, kind: HomeRuleKind, preselect: PreselectPolicy, keepsAppsWorking: Set<String> = [],
        system: Set<String> = []
    ) {
        self.group = group
        self.kind = kind
        self.preselect = preselect
        self.keepsAppsWorking = keepsAppsWorking
        self.system = system
    }
}

/// The rules for the home folder. The exact rule wins over a general one: `children` and `containerCaches` skip a
/// child whose path equals an `exact` path or lies under it.
public enum CleanupCatalog {
    /// Folders of `~/Library/Caches` that macOS's own frameworks and daemons write under names without the
    /// `com.apple.` prefix: CloudKit (cloudd), GeoServices (Maps, geod), GameKit (Game Center), PassKit (Wallet),
    /// FamilyCircle (Family Sharing), TemporaryItems (the system's temporary files), Metadata (Spotlight),
    /// SiriTTS (Siri voices). Shown as system caches, never preselected.
    public static let appleCacheNames: Set<String> = [
        "CloudKit", "GeoServices", "GameKit", "PassKit", "FamilyCircle", "TemporaryItems", "Metadata", "SiriTTS",
    ]

    /// Browsers of test runners: not downloaded again by themselves (tests fail until `npx playwright install`
    /// or a puppeteer reinstall), so they need an individual click.
    public static let testRunnerBrowsers: Set<String> = ["ms-playwright", "puppeteer"]

    public static let homeRules: [HomeRule] = {
        let packageCaches = [
            ".npm/_cacache", "Library/Caches/Yarn", "Library/pnpm/store", "Library/Caches/Homebrew",
            ".gradle/caches", "Library/Caches/CocoaPods", "Library/Caches/pip", ".cache/pip", ".cache/uv",
            ".bun/install/cache", ".bundle/cache", "go/pkg/mod", ".cargo/registry/cache", "Library/Caches/node-gyp",
        ]
        let deviceSupport = ["iOS", "watchOS", "tvOS", "visionOS"].map {
            HomeRule(
                group: .xcodeDeviceSupport, kind: .children("Library/Developer/Xcode/\($0) DeviceSupport"),
                preselect: .never)
        }
        return [
            HomeRule(group: .xcodeDerivedData, kind: .exact("Library/Developer/Xcode/DerivedData"), preselect: .always),
            HomeRule(group: .xcodeArchives, kind: .exact("Library/Developer/Xcode/Archives"), preselect: .never),
        ] + deviceSupport
            + packageCaches.map { HomeRule(group: .packageCaches, kind: .exact($0), preselect: .always) } + [
                HomeRule(
                    group: .packageCaches, kind: .exact("Library/Caches/ms-playwright"), preselect: .never,
                    keepsAppsWorking: ["ms-playwright"]),
                HomeRule(group: .packageCaches, kind: .children(".npm/_npx"), preselect: .always),
                HomeRule(
                    group: .appCaches, kind: .children("Library/Caches"), preselect: .exceptPrefix("com.apple."),
                    system: appleCacheNames),
                HomeRule(
                    group: .userCaches, kind: .children(".cache"),
                    preselect: .allowlist(["uv", "pip", "pre-commit", "node", "node-gyp", "rubocop_cache", "selenium", "gh"]),
                    keepsAppsWorking: Set(["huggingface", "codex-runtimes", "torch", "whisper", "lm-studio", "ollama"])
                        .union(testRunnerBrowsers)),
                HomeRule(group: .containerCaches, kind: .containerCaches, preselect: .always),
                HomeRule(group: .logs, kind: .children("Library/Logs"), preselect: .olderThan(days: 14)),
                HomeRule(group: .installers, kind: .installers, preselect: .olderThan(days: 14)),
            ]
    }()
}
