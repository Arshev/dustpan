import DustpanCore
import Foundation
import ServiceManagement
import Testing

@testable import Dustpan

/// A fresh defaults suite, removed when the test is done.
private final class Suite {
    let name = "dustpan-space-watch-test-\(UUID().uuidString)"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

@MainActor private func makeModel(
    _ agent: FakeSpaceWatchAgent, _ suite: Suite,
    permission: FakeNotificationPermission = FakeNotificationPermission()
) -> SpaceWatchModel {
    SpaceWatchModel(agent: agent, permission: permission, defaults: suite.defaults)
}

@MainActor @Suite struct SpaceWatchModelTests {
    @Test func offByDefault() {
        let agent = FakeSpaceWatchAgent()
        let permission = FakeNotificationPermission(.notDetermined)
        let suite = Suite()
        let model = makeModel(agent, suite, permission: permission)
        #expect(!model.isOn)
        #expect(model.problem == nil)
        #expect(agent.registers == 0 && agent.unregisters == 0 && permission.requests == 0)
    }

    @Test func systemStatusMapping() {
        // Never-registered agents read notFound in a bundled app: that is "off", not "unavailable".
        #expect(LiveSpaceWatchAgent.map(.notFound, bundled: true) == .notRegistered)
        #expect(LiveSpaceWatchAgent.map(.notFound, bundled: false) == .notFound)
        #expect(LiveSpaceWatchAgent.map(.notRegistered, bundled: true) == .notRegistered)
        #expect(LiveSpaceWatchAgent.map(.enabled, bundled: true) == .enabled)
        #expect(LiveSpaceWatchAgent.map(.requiresApproval, bundled: true) == .requiresApproval)
    }

    @Test func notFoundAgentShowsUnavailable() async {
        let suite = Suite()
        let model = makeModel(FakeSpaceWatchAgent(status: .notFound), suite)
        await model.refresh()
        #expect(!model.isOn)
        #expect(model.problem == .unavailable)
    }

    @Test func turningOnRegistersThenAsks() async {
        let agent = FakeSpaceWatchAgent()
        let permission = FakeNotificationPermission(.notDetermined)
        let suite = Suite()
        let model = makeModel(agent, suite, permission: permission)
        agent.currentStatus = .notRegistered
        await model.setOn(true)
        #expect(agent.registers == 1)
        #expect(permission.requests == 1)
        #expect(suite.defaults.bool(forKey: SpaceWatchKey.enabled))
        #expect(model.isOn)
    }

    @Test func toggleStaysOnWhileThePromptIsOpen() async {
        let agent = FakeSpaceWatchAgent()
        let permission = FakeNotificationPermission(.notDetermined)
        let model = makeModel(agent, Suite(), permission: permission)
        let seen = Seen()
        permission.onRequest = { await seen.record(model.isOn) }
        await model.setOn(true)
        #expect(await seen.value == true)
    }

    @Test func allowedPermissionIsNotAskedAgain() async {
        let agent = FakeSpaceWatchAgent(status: .enabled)
        let permission = FakeNotificationPermission(.allowed)
        let model = makeModel(agent, Suite(), permission: permission)
        await model.setOn(true)
        #expect(permission.requests == 0)
        #expect(model.problem == nil)
    }

    @Test func registerFailureIsUnavailable() async {
        let agent = FakeSpaceWatchAgent(registerFails: true)
        let permission = FakeNotificationPermission(.notDetermined)
        let suite = Suite()
        let model = makeModel(agent, suite, permission: permission)
        await model.setOn(true)
        #expect(!model.isOn)
        #expect(!suite.defaults.bool(forKey: SpaceWatchKey.enabled))
        #expect(model.problem == .unavailable)
        #expect(permission.requests == 0)
        await model.refresh()
        #expect(model.problem == .unavailable)
    }

    @Test func requiresApprovalShowsRow() async {
        let agent = FakeSpaceWatchAgent(status: .requiresApproval)
        let model = makeModel(agent, Suite())
        await model.setOn(true)
        #expect(model.isOn)
        #expect(model.problem == .needsApproval)
    }

    @Test func deniedShowsRow() async {
        let agent = FakeSpaceWatchAgent(status: .enabled)
        let model = makeModel(agent, Suite(), permission: FakeNotificationPermission(.denied))
        await model.setOn(true)
        #expect(model.isOn)
        #expect(model.problem == .notificationsOff)
    }

    @Test func turningOffUnregisters() async {
        let agent = FakeSpaceWatchAgent(status: .enabled)
        let suite = Suite()
        let model = makeModel(agent, suite, permission: FakeNotificationPermission(.denied))
        await model.setOn(true)
        await model.setOn(false)
        #expect(agent.unregisters == 1)
        #expect(!suite.defaults.bool(forKey: SpaceWatchKey.enabled))
        #expect(!model.isOn)
        #expect(model.problem == nil)
    }

    @Test func systemSideOffWins() async {
        let agent = FakeSpaceWatchAgent(status: .notRegistered)
        let suite = Suite()
        suite.defaults.set(true, forKey: SpaceWatchKey.enabled)
        let model = makeModel(agent, suite)
        await model.refresh()
        #expect(!model.isOn)
        #expect(!suite.defaults.bool(forKey: SpaceWatchKey.enabled))
        #expect(agent.registers == 0)
    }

    @Test func storedOnWithRegisteredAgentIsOnAfterRefresh() async {
        let agent = FakeSpaceWatchAgent(status: .enabled)
        let suite = Suite()
        suite.defaults.set(true, forKey: SpaceWatchKey.enabled)
        let model = makeModel(agent, suite)
        await model.refresh()
        #expect(model.isOn)
        #expect(model.problem == nil)
    }

    @Test func thresholdIsClampedOnReadAndWrite() {
        let suite = Suite()
        suite.defaults.set(0, forKey: SpaceWatchKey.thresholdGB)
        let model = makeModel(FakeSpaceWatchAgent(), suite)
        #expect(model.thresholdGB == 5)

        model.thresholdGB = 1000
        #expect(suite.defaults.integer(forKey: SpaceWatchKey.thresholdGB) == 500)
        #expect(model.thresholdGB == 500)

        model.thresholdGB = 37
        #expect(suite.defaults.integer(forKey: SpaceWatchKey.thresholdGB) == 35)
        #expect(model.thresholdGB == 35)

        model.thresholdGB = 1
        #expect(suite.defaults.integer(forKey: SpaceWatchKey.thresholdGB) == 5)
    }

    @Test func missingThresholdIsTheDefault() {
        let model = makeModel(FakeSpaceWatchAgent(), Suite())
        #expect(model.thresholdGB == 20)
    }

    @Test func settingsButtonsOpenTheRightPane() {
        let agent = FakeSpaceWatchAgent()
        let permission = FakeNotificationPermission()
        let model = makeModel(agent, Suite(), permission: permission)
        model.openSystemSettings(for: .needsApproval)
        model.openSystemSettings(for: .notificationsOff)
        #expect(agent.opened == 1 && permission.opened == 1)
    }
}

private actor Seen {
    private(set) var value: Bool?
    func record(_ v: Bool) { value = v }
}
