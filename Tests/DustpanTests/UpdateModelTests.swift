import Foundation
import Testing

@testable import Dustpan
@testable import DustpanCore

private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let hour: TimeInterval = 3600

/// A fresh defaults suite, removed when the test is done.
private final class Suite {
    let name = "dustpan-update-test-\(UUID().uuidString)"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

@MainActor private func makeModel(
    _ fetcher: FakeUpdateFetcher, _ suite: Suite, current: String? = "0.1.0", at date: Date = start,
    opened: OpenedURLs = OpenedURLs()
) -> UpdateModel {
    UpdateModel(
        fetcher: fetcher, defaults: suite.defaults, currentVersion: current, now: { date },
        openURL: { opened.urls.append($0) })
}

@MainActor private final class OpenedURLs { var urls: [URL] = [] }

/// Found 0.3.0 and hidden 0.2.0 on disk: a banner is restored at init.
private func seedStoredUpdate(_ suite: Suite) {
    suite.defaults.set("0.3.0", forKey: SettingsKey.foundUpdateVersion)
    suite.defaults.set("https://github.com/Arshev/dustpan/releases/tag/v0.3.0", forKey: SettingsKey.foundUpdatePage)
    suite.defaults.set("0.2.0", forKey: SettingsKey.hiddenUpdateVersion)
    suite.defaults.set(start.addingTimeInterval(-48 * hour), forKey: SettingsKey.lastUpdateCheck)
}

@MainActor private func expectStoredUpdateUntouched(_ suite: Suite, _ model: UpdateModel) {
    #expect(suite.defaults.string(forKey: SettingsKey.foundUpdateVersion) == "0.3.0")
    #expect(
        suite.defaults.string(forKey: SettingsKey.foundUpdatePage)
            == "https://github.com/Arshev/dustpan/releases/tag/v0.3.0")
    #expect(suite.defaults.string(forKey: SettingsKey.hiddenUpdateVersion) == "0.2.0")
    #expect(
        suite.defaults.object(forKey: SettingsKey.lastUpdateCheck) as? Date == start.addingTimeInterval(-48 * hour))
    #expect(model.banner?.version == ReleaseVersion("0.3.0"))
}

private func httpAnswer(_ status: Int, _ text: String = "") -> FakeUpdateFetcher {
    FakeUpdateFetcher(.answer(status: status, body: Data(text.utf8)))
}

/// Three minutes, not one: these tests share the main actor with the snapshot suites, and on a slow CI runner a test
/// that waits for a held fake can sit behind seconds of rendering (the whole app run takes ~45 s on a normal one).
@MainActor @Suite(.timeLimit(.minutes(3))) struct UpdateModelTests {
    @Test func launchCheckFindsNewerVersion() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        let model = makeModel(fetcher, suite)
        await model.checkAtLaunch()
        #expect(model.banner?.version == ReleaseVersion("0.2.0"))
        #expect(model.notice == nil)
        #expect(suite.defaults.object(forKey: SettingsKey.lastUpdateCheck) as? Date == start)
        #expect(suite.defaults.string(forKey: SettingsKey.foundUpdateVersion) == "0.2.0")
        #expect(await fetcher.calls == 1)
    }

    @Test func launchCheckRespectsToggleAndInterval() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        let model = makeModel(fetcher, suite)
        suite.defaults.set(false, forKey: SettingsKey.checkForUpdates)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 0)

        suite.defaults.set(true, forKey: SettingsKey.checkForUpdates)
        suite.defaults.set(start.addingTimeInterval(-hour), forKey: SettingsKey.lastUpdateCheck)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 0)

        suite.defaults.set(start.addingTimeInterval(-25 * hour), forKey: SettingsKey.lastUpdateCheck)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 1)
    }

    @Test func launchCheckOfflineIsSilent() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher(.failure(URLError(.notConnectedToInternet)))
        let model = makeModel(fetcher, suite)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 1)
        #expect(model.notice == nil)
        #expect(model.banner == nil)
        #expect(suite.defaults.object(forKey: SettingsKey.lastUpdateCheck) == nil)
        #expect(!model.isChecking)
    }

    @Test func failedLaunchCheckLeavesStoredUpdateAlone() async {
        let suite = Suite()
        seedStoredUpdate(suite)
        let fetcher = FakeUpdateFetcher(.failure(URLError(.notConnectedToInternet)))
        let model = makeModel(fetcher, suite)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 1)
        expectStoredUpdateUntouched(suite, model)
    }

    @Test(arguments: [500, 403]) func failedManualCheckLeavesStoredUpdateAlone(status: Int) async {
        let suite = Suite()
        seedStoredUpdate(suite)
        let model = makeModel(httpAnswer(status, "{}"), suite)
        await model.checkNow()
        #expect(model.notice == .failed(.httpStatus(status)))
        expectStoredUpdateUntouched(suite, model)
    }

    @Test func offlineManualCheckLeavesStoredUpdateAlone() async {
        let suite = Suite()
        seedStoredUpdate(suite)
        let model = makeModel(FakeUpdateFetcher(.failure(URLError(.notConnectedToInternet))), suite)
        await model.checkNow()
        expectStoredUpdateUntouched(suite, model)
    }

    @Test func launchCheckHttpErrorIsSilent() async {
        let suite = Suite(), fetcher = httpAnswer(403, "{}")
        let model = makeModel(fetcher, suite)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 1)
        #expect(model.notice == nil)
        #expect(model.banner == nil)
        #expect(suite.defaults.object(forKey: SettingsKey.lastUpdateCheck) == nil)
    }

    @Test(arguments: [nil, "dev"] as [String?]) func launchCheckSkipsBuildWithoutVersion(version: String?) async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        let model = makeModel(fetcher, suite, current: version)
        await model.checkAtLaunch()
        #expect(await fetcher.calls == 0)
        #expect(model.notice == nil)
        #expect(model.banner == nil)
    }

    @Test func bannerSurvivesRelaunchWithinADay() async {
        let suite = Suite()
        await makeModel(FakeUpdateFetcher.release("v0.2.0"), suite).checkAtLaunch()
        let fetcher = FakeUpdateFetcher.release("v0.2.0")
        let relaunched = makeModel(fetcher, suite, at: start.addingTimeInterval(hour))
        await relaunched.checkAtLaunch()
        #expect(await fetcher.calls == 0)
        #expect(relaunched.banner?.version == ReleaseVersion("0.2.0"))
    }

    @Test func restoredBannerDisappearsAfterUpdating() async {
        let suite = Suite()
        suite.defaults.set("0.2.0", forKey: SettingsKey.foundUpdateVersion)
        #expect(makeModel(FakeUpdateFetcher.release("v0.2.0"), suite, current: "0.2.0").banner == nil)
        #expect(makeModel(FakeUpdateFetcher.release("v0.2.0"), suite, current: "0.1.0").banner != nil)
    }

    @Test func restoredUntrustedPageFallsBack() async {
        let suite = Suite()
        suite.defaults.set("0.2.0", forKey: SettingsKey.foundUpdateVersion)
        suite.defaults.set("https://evil.example/x", forKey: SettingsKey.foundUpdatePage)
        let model = makeModel(FakeUpdateFetcher.release("v0.2.0"), suite)
        #expect(model.banner?.page == URL(string: "https://github.com/Arshev/dustpan/releases/tag/v0.2.0"))
    }

    @Test func restoredTrustedPageIsKept() async {
        let suite = Suite()
        let page = "https://github.com/Arshev/dustpan/releases/tag/v0.2.0#notes"
        suite.defaults.set("0.2.0", forKey: SettingsKey.foundUpdateVersion)
        suite.defaults.set(page, forKey: SettingsKey.foundUpdatePage)
        #expect(makeModel(FakeUpdateFetcher.release("v0.2.0"), suite).banner?.page == URL(string: page))
    }

    @Test func restoredHiddenVersionStaysHidden() async {
        let suite = Suite()
        suite.defaults.set("0.2.0", forKey: SettingsKey.foundUpdateVersion)
        suite.defaults.set("0.2.0", forKey: SettingsKey.hiddenUpdateVersion)
        #expect(makeModel(FakeUpdateFetcher.release("v0.2.0"), suite).banner == nil)
    }

    @Test func hideKeepsTheVersionHiddenUntilANewerOne() async {
        let suite = Suite()
        let first = makeModel(FakeUpdateFetcher.release("v0.2.0"), suite)
        await first.checkAtLaunch()
        first.hide()
        #expect(first.banner == nil)
        #expect(suite.defaults.string(forKey: SettingsKey.hiddenUpdateVersion) == "0.2.0")

        let sameFetcher = FakeUpdateFetcher.release("v0.2.0")
        let same = makeModel(sameFetcher, suite, at: start.addingTimeInterval(25 * hour))
        await same.checkAtLaunch()
        #expect(await sameFetcher.calls == 1)
        #expect(same.banner == nil)

        let newer = makeModel(FakeUpdateFetcher.release("v0.3.0"), suite, at: start.addingTimeInterval(50 * hour))
        await newer.checkAtLaunch()
        #expect(newer.banner?.version == ReleaseVersion("0.3.0"))
    }

    @Test func hideWithoutBannerDoesNothing() async {
        let suite = Suite()
        let model = makeModel(FakeUpdateFetcher.release("v0.2.0"), suite)
        model.hide()
        #expect(suite.defaults.object(forKey: SettingsKey.hiddenUpdateVersion) == nil)
    }

    @Test func manualCheckIgnoresAndClearsHidden() async {
        let suite = Suite()
        suite.defaults.set("0.2.0", forKey: SettingsKey.hiddenUpdateVersion)
        let model = makeModel(FakeUpdateFetcher.release("v0.2.0"), suite)
        await model.checkNow()
        #expect(model.banner?.version == ReleaseVersion("0.2.0"))
        #expect(suite.defaults.object(forKey: SettingsKey.hiddenUpdateVersion) == nil)
        #expect(model.notice == nil)
    }

    @Test func manualCheckUpToDate() async {
        let suite = Suite()
        suite.defaults.set("0.2.0", forKey: SettingsKey.foundUpdateVersion)
        suite.defaults.set("https://github.com/Arshev/dustpan/releases/tag/v0.2.0", forKey: SettingsKey.foundUpdatePage)
        let model = makeModel(FakeUpdateFetcher.release("v0.1.0"), suite)
        #expect(model.banner != nil)
        await model.checkNow()
        #expect(model.notice == .upToDate(version: "0.1.0"))
        #expect(model.banner == nil)
        #expect(suite.defaults.object(forKey: SettingsKey.lastUpdateCheck) as? Date == start)
        #expect(suite.defaults.object(forKey: SettingsKey.foundUpdateVersion) == nil)
        #expect(suite.defaults.object(forKey: SettingsKey.foundUpdatePage) == nil)
    }

    @Test func manualCheckWorksWithToggleOff() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        suite.defaults.set(false, forKey: SettingsKey.checkForUpdates)
        await makeModel(fetcher, suite).checkNow()
        #expect(await fetcher.calls == 1)
    }

    @Test func manualCheckFailures() async {
        let cases: [(FakeUpdateFetcher, String?, UpdateModel.Notice, Int)] = [
            (
                FakeUpdateFetcher(.failure(URLError(.notConnectedToInternet))), "0.1.0",
                .failed(.network(URLError(.notConnectedToInternet).localizedDescription)), 1
            ),
            (httpAnswer(500, "{}"), "0.1.0", .failed(.httpStatus(500)), 1),
            (httpAnswer(200, "<html>"), "0.1.0", .failed(.unreadable), 1),
            (FakeUpdateFetcher.release("v0.2.0"), nil, .failed(.unknownVersion), 0),
        ]
        for (fetcher, version, expected, calls) in cases {
            let suite = Suite()
            let model = makeModel(fetcher, suite, current: version)
            await model.checkNow()
            #expect(model.notice == expected)
            #expect(await fetcher.calls == calls)
            #expect(suite.defaults.object(forKey: SettingsKey.lastUpdateCheck) == nil)
            #expect(model.banner == nil)
            #expect(!model.isChecking)
        }
    }

    @Test func doubleClickSendsOneRequest() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        await fetcher.holdNextFetch()
        let model = makeModel(fetcher, suite)
        async let first: Void = model.checkNow()
        async let second: Void = model.checkNow()
        await fetcher.waitUntilHeld()
        #expect(model.isChecking)
        await fetcher.releaseHeld()
        _ = await (first, second)
        #expect(await fetcher.calls == 1)
        #expect(!model.isChecking)
    }

    @Test func launchCheckIsIgnoredWhileChecking() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        await fetcher.holdNextFetch()
        let model = makeModel(fetcher, suite)
        async let manual: Void = model.checkNow()
        await fetcher.waitUntilHeld()
        await model.checkAtLaunch()
        await fetcher.releaseHeld()
        await manual
        #expect(await fetcher.calls == 1)
    }

    @Test func downloadOpensTheBannerPage() async {
        let suite = Suite(), opened = OpenedURLs()
        let model = makeModel(FakeUpdateFetcher.release("v0.2.0"), suite, opened: opened)
        model.download()
        #expect(opened.urls.isEmpty)
        await model.checkNow()
        model.download()
        #expect(opened.urls == [UpdateCheck.releasePage(for: ReleaseVersion("0.2.0")!)])
    }

    @Test func requestIsTheCoreRequest() async {
        let suite = Suite(), fetcher = FakeUpdateFetcher.release("v0.2.0")
        await makeModel(fetcher, suite).checkNow()
        #expect(await fetcher.lastRequest == UpdateCheck.request(appVersion: "0.1.0"))
    }
}
