import AppKit
import DustpanCore
import Foundation
import Observation
import ServiceManagement
import UserNotifications

/// What the system says about the space watch launch agent.
enum AgentStatus: Sendable { case notRegistered, enabled, requiresApproval, notFound }

/// The space watch launch agent as the system sees it. The app uses `LiveSpaceWatchAgent`; tests pass a fake.
protocol SpaceWatchAgent: Sendable {
    func status() -> AgentStatus
    func register() throws
    func unregister() async throws
    func openLoginItems()
}

enum NotificationAuthorization: Sendable { case notDetermined, denied, allowed }

/// The app's own permission to post notifications. The helper posts under the app's identity, so what the app is
/// allowed is what the helper can show.
protocol NotificationPermission: Sendable {
    func status() async -> NotificationAuthorization
    func request() async -> Bool
    func openSettings()
}

struct LiveSpaceWatchAgent: SpaceWatchAgent {
    static let plistName = "io.github.arshev.dustpan.space-watch.plist"

    private var service: SMAppService { SMAppService.agent(plistName: Self.plistName) }

    func status() -> AgentStatus { Self.map(service.status, bundled: LiveNotificationPermission.hasBundle) }

    /// The system reads `.notFound` for an agent that is in the bundle but was never registered, so in a bundled app
    /// that means "off". `.notFound` stays only for a build that is not an app bundle (`swift run`).
    static func map(_ status: SMAppService.Status, bundled: Bool) -> AgentStatus {
        switch status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: bundled ? .notRegistered : .notFound
        @unknown default: .notFound
        }
    }

    func register() throws {
        // Registering twice is an error the user could not act on; an agent that is there already is what we want.
        if status() == .enabled || status() == .requiresApproval { return }
        try service.register()
    }

    func unregister() async throws {
        try await service.unregister()
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

struct LiveNotificationPermission: NotificationPermission {
    /// `UNUserNotificationCenter.current()` raises outside an app bundle (`swift run`).
    static var hasBundle: Bool { Bundle.main.bundleIdentifier != nil }

    func status() async -> NotificationAuthorization {
        guard Self.hasBundle else { return .notDetermined }
        return switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        default: .allowed
        }
    }

    func request() async -> Bool {
        guard Self.hasBundle else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
    }

    func openSettings() {
        guard Self.hasBundle else { return }
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=io.github.arshev.dustpan")
        {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The low disk space warning in Settings: the toggle, the threshold and the one problem row.
@MainActor @Observable final class SpaceWatchModel {
    enum Problem: Equatable { case needsApproval, notificationsOff, unavailable }

    private(set) var isOn = false
    private(set) var problem: Problem?
    /// The threshold in GB: always inside `SpaceWatchThreshold.range` and on its step.
    var thresholdGB: Int {
        get { threshold }
        set {
            threshold = SpaceWatchThreshold.effectiveGB(newValue)
            defaults.set(threshold, forKey: SpaceWatchKey.thresholdGB)
        }
    }

    private var threshold: Int
    private let agent: any SpaceWatchAgent
    private let permission: any NotificationPermission
    private let defaults: UserDefaults

    init(agent: any SpaceWatchAgent, permission: any NotificationPermission, defaults: UserDefaults = .standard) {
        self.agent = agent
        self.permission = permission
        self.defaults = defaults
        threshold = SpaceWatchThreshold.effectiveGB(defaults.object(forKey: SpaceWatchKey.thresholdGB))
    }

    func setOn(_ on: Bool) async {
        if on {
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            do {
                try agent.register()
            } catch {
                defaults.set(false, forKey: SpaceWatchKey.enabled)
                isOn = false
                problem = .unavailable
                return
            }
            // On while the system prompt is open, so the toggle does not snap back; `refresh()` settles the rest.
            isOn = true
            if await permission.status() == .notDetermined { _ = await permission.request() }
            await refresh()
        } else {
            defaults.set(false, forKey: SpaceWatchKey.enabled)
            // If this fails the helper is still scheduled, but with the flag off it exits before doing anything.
            try? await agent.unregister()
            isOn = false
            problem = nil
        }
    }

    /// Re-reads what the system says. The system can turn the background item off behind the app's back: then the
    /// toggle shows off and the flag is cleared; the app does not register again by itself.
    func refresh() async {
        let flag = defaults.bool(forKey: SpaceWatchKey.enabled)
        let status = agent.status()
        let registered = status == .enabled || status == .requiresApproval
        if flag && !registered { defaults.set(false, forKey: SpaceWatchKey.enabled) }
        isOn = flag && registered
        guard isOn else {
            // `.notFound`: the system does not know the agent, e.g. a build that is not an app bundle.
            if status == .notFound { problem = .unavailable } else if problem != .unavailable { problem = nil }
            return
        }
        if status == .requiresApproval {
            problem = .needsApproval
        } else if await permission.status() == .denied {
            problem = .notificationsOff
        } else {
            problem = nil
        }
    }

    func openSystemSettings(for problem: Problem) {
        switch problem {
        case .needsApproval: agent.openLoginItems()
        case .notificationsOff: permission.openSettings()
        case .unavailable: break
        }
    }
}
