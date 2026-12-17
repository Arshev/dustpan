import AppKit
import DustpanCore
import Foundation
import Observation

/// Sends the update check's request. The app uses `LiveUpdateFetcher`; tests pass a fake.
protocol UpdateFetching: Sendable {
    /// The HTTP status (0 when the response is not HTTP) and the body.
    func fetch(_ request: URLRequest) async throws -> (status: Int, body: Data)
}

struct LiveUpdateFetcher: UpdateFetching {
    private let session = URLSession(configuration: .ephemeral)

    func fetch(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

@MainActor @Observable final class UpdateModel {
    enum FailureReason: Equatable { case network(String), httpStatus(Int), unreadable, unknownVersion }
    enum Notice: Equatable { case upToDate(version: String), failed(FailureReason) }

    /// The banner's release; nil hides the banner.
    private(set) var banner: LatestRelease?
    /// The manual check's answer, shown as an alert; the view sets it back to nil.
    var notice: Notice?
    private(set) var isChecking = false

    private let fetcher: any UpdateFetching
    private let defaults: UserDefaults
    private let current: ReleaseVersion?
    private let currentText: String?
    private let now: @Sendable () -> Date
    private let openURL: @MainActor (URL) -> Void

    init(
        fetcher: any UpdateFetching = LiveUpdateFetcher(), defaults: UserDefaults = .standard,
        currentVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        now: @escaping @Sendable () -> Date = { Date() },
        openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.fetcher = fetcher
        self.defaults = defaults
        currentText = currentVersion
        current = currentVersion.flatMap { ReleaseVersion($0) }
        self.now = now
        self.openURL = openURL
        restoreBanner()
    }

    func checkAtLaunch() async {
        guard let current, !isChecking else { return }
        let enabled = defaults.object(forKey: SettingsKey.checkForUpdates) as? Bool ?? true
        let last = defaults.object(forKey: SettingsKey.lastUpdateCheck) as? Date
        guard UpdateCheck.isAutomaticCheckDue(enabled: enabled, lastSuccess: last, now: now()) else { return }
        isChecking = true
        defer { isChecking = false }
        do { record(try await latest(current: current)) } catch {}  // silent: the next launch tries again
    }

    func checkNow() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        guard let current, let currentText else {
            notice = .failed(.unknownVersion)
            return
        }
        do {
            let found = try await latest(current: current)
            if found != nil { defaults.removeObject(forKey: SettingsKey.hiddenUpdateVersion) }
            record(found)
            if found == nil { notice = .upToDate(version: currentText) }
        } catch let failure as UpdateCheckFailure {
            switch failure {
            case .httpStatus(let status): notice = .failed(.httpStatus(status))
            case .unreadable: notice = .failed(.unreadable)
            }
        } catch {
            notice = .failed(.network(error.localizedDescription))
        }
    }

    func hide() {
        guard let banner else { return }
        defaults.set(banner.version.description, forKey: SettingsKey.hiddenUpdateVersion)
        self.banner = nil
    }

    func download() {
        if let banner { openURL(banner.page) }
    }

    private func latest(current: ReleaseVersion) async throws -> LatestRelease? {
        let request = UpdateCheck.request(appVersion: current.description)
        let (status, body) = try await fetcher.fetch(request)
        return try UpdateCheck.newerRelease(status: status, body: body, current: current)
    }

    /// A successful check: remember when, and what was found.
    private func record(_ release: LatestRelease?) {
        defaults.set(now(), forKey: SettingsKey.lastUpdateCheck)
        guard let release else {
            defaults.removeObject(forKey: SettingsKey.foundUpdateVersion)
            defaults.removeObject(forKey: SettingsKey.foundUpdatePage)
            banner = nil
            return
        }
        defaults.set(release.version.description, forKey: SettingsKey.foundUpdateVersion)
        defaults.set(release.page.absoluteString, forKey: SettingsKey.foundUpdatePage)
        banner = shows(release.version) ? release : nil
    }

    private func shows(_ version: ReleaseVersion) -> Bool {
        let hidden = defaults.string(forKey: SettingsKey.hiddenUpdateVersion).flatMap { ReleaseVersion($0) }
        return UpdateCheck.shouldShowBanner(found: version, hidden: hidden)
    }

    private func restoreBanner() {
        guard let current,
            let version = defaults.string(forKey: SettingsKey.foundUpdateVersion).flatMap({ ReleaseVersion($0) }),
            version > current, shows(version)
        else { return }
        var page = UpdateCheck.releasePage(for: version)
        if let stored = defaults.string(forKey: SettingsKey.foundUpdatePage).flatMap({ URL(string: $0) }),
            UpdateCheck.isTrustedReleasePage(stored)
        {
            page = stored
        }
        banner = LatestRelease(version: version, page: page)
    }
}
