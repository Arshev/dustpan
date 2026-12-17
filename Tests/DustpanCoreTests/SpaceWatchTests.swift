import Foundation
import Testing

@testable import DustpanCore

private let GB: Int64 = 1_000_000_000
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private actor FakeNotifier: SpaceWatchNotifying {
    struct Failure: Error {}
    private(set) var posts: [(free: Int64, threshold: Int64)] = []
    private let fails: Bool

    init(fails: Bool = false) { self.fails = fails }

    func post(free: Int64, threshold: Int64) async throws {
        if fails { throw Failure() }
        posts.append((free, threshold))
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func hit() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

private struct Unreadable: Error {}

private func withDefaults(_ body: (UserDefaults) async throws -> Void) async rethrows {
    let name = "dustpan-tests-\(UUID())"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    try await body(defaults)
}

@Suite struct SpaceWatchTests {
    @Test func lowAfterEnoughNotifies() {
        let r = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB, state: .init(wasLow: false, lastNotified: nil), now: t0)
        #expect(r.notify && r.state == .init(wasLow: true, lastNotified: t0))
    }

    @Test func exactlyAtThresholdIsEnough() {
        let r = SpaceWatchRule.decide(free: 20 * GB, threshold: 20 * GB, state: .init(wasLow: true, lastNotified: t0), now: t0)
        #expect(!r.notify && r.state == .init(wasLow: false, lastNotified: t0))
    }

    @Test func stillLowWithinThreeHoursIsQuiet() {
        let state = SpaceWatchState(wasLow: true, lastNotified: t0)
        let r = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB, state: state, now: t0.addingTimeInterval(10_799))
        #expect(!r.notify && r.state == state)
    }

    @Test func stillLowAfterThreeHoursReminds() {
        let now = t0.addingTimeInterval(10_800)
        let r = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB, state: .init(wasLow: true, lastNotified: t0), now: now)
        #expect(r.notify && r.state == .init(wasLow: true, lastNotified: now))
    }

    @Test func futureLastNotifiedIsDue() {
        let r = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB,
                                      state: .init(wasLow: true, lastNotified: t0.addingTimeInterval(86_400)), now: t0)
        #expect(r.notify && r.state == .init(wasLow: true, lastNotified: t0))
    }

    @Test func recoveryRearms() {
        var state = SpaceWatchState(wasLow: false, lastNotified: nil)
        let first = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB, state: state, now: t0)
        #expect(first.notify)
        state = first.state
        let enough = SpaceWatchRule.decide(free: 30 * GB, threshold: 20 * GB, state: state, now: t0.addingTimeInterval(30))
        #expect(!enough.notify && !enough.state.wasLow)
        let again = SpaceWatchRule.decide(free: 14 * GB, threshold: 20 * GB, state: enough.state, now: t0.addingTimeInterval(60))
        #expect(again.notify)
    }

    @Test func thresholdIsClampedAndDefaulted() {
        #expect(SpaceWatchThreshold.clampedGB(nil) == 20)
        #expect(SpaceWatchThreshold.clampedGB("50") == 20)
        #expect(SpaceWatchThreshold.clampedGB(0) == 5)
        #expect(SpaceWatchThreshold.clampedGB(-3) == 5)
        #expect(SpaceWatchThreshold.clampedGB(10_000) == 500)
        #expect(SpaceWatchThreshold.clampedGB(35) == 35)
        #expect(SpaceWatchThreshold.clampedGB(true) == 20)
        #expect(SpaceWatchThreshold.clampedGB(NSNumber(value: true)) == 20)
        #expect(SpaceWatchThreshold.clampedGB(NSNumber(value: 40)) == 40)
        #expect(SpaceWatchThreshold.bytes(gb: 20) == 20 * GB)
    }

    @Test func effectiveThresholdSnapsDownToTheStep() {
        #expect(SpaceWatchThreshold.effectiveGB(37) == 35)
        #expect(SpaceWatchThreshold.effectiveGB(35) == 35)
        #expect(SpaceWatchThreshold.effectiveGB(7) == 5)
        #expect(SpaceWatchThreshold.effectiveGB(0) == 5)
        #expect(SpaceWatchThreshold.effectiveGB(10_000) == 500)
        #expect(SpaceWatchThreshold.effectiveGB(nil) == 20)
        #expect(SpaceWatchThreshold.effectiveGB("37") == 20)
    }

    @Test func helperUsesTheSnappedThreshold() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(37, forKey: SpaceWatchKey.thresholdGB)
            let notifier = FakeNotifier()
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { 36 * GB }, notifier: notifier, now: t0)
            #expect(outcome == .enough)
            #expect(await notifier.posts.isEmpty)
            let low = await SpaceWatch.run(defaults: defaults, freeSpace: { 34 * GB }, notifier: notifier, now: t0)
            #expect(low == .notified)
            #expect(await notifier.posts.first?.threshold == 35 * GB)
        }
    }

    @Test func notificationIdentifierIsShared() {
        #expect(SpaceWatchKey.notificationIdentifier == "space-watch.low")
    }

    @Test(arguments: [false, true]) func disabledExitsBeforeMeasuring(explicitFalse: Bool) async {
        await withDefaults { defaults in
            if explicitFalse { defaults.set(false, forKey: SpaceWatchKey.enabled) }
            let counter = CallCounter()
            let notifier = FakeNotifier()
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { counter.hit(); return 1 * GB },
                                               notifier: notifier, now: t0)
            #expect(outcome == .disabled)
            #expect(counter.count == 0)
            #expect(await notifier.posts.isEmpty)
        }
    }

    @Test func unreadableFreeSpaceIsSilent() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(true, forKey: SpaceWatchKey.wasLow)
            defaults.set(t0, forKey: SpaceWatchKey.lastNotified)
            let notifier = FakeNotifier()
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { throw Unreadable() },
                                               notifier: notifier, now: t0.addingTimeInterval(99_999))
            #expect(outcome == .unreadable)
            #expect(await notifier.posts.isEmpty)
            #expect(defaults.bool(forKey: SpaceWatchKey.wasLow))
            #expect(defaults.object(forKey: SpaceWatchKey.lastNotified) as? Date == t0)
        }
    }

    @Test func runNotifiesAndRecords() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(20, forKey: SpaceWatchKey.thresholdGB)
            let notifier = FakeNotifier()
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { 14 * GB }, notifier: notifier, now: t0)
            #expect(outcome == .notified)
            let posts = await notifier.posts
            #expect(posts.count == 1 && posts[0].free == 14 * GB && posts[0].threshold == 20 * GB)
            #expect(defaults.bool(forKey: SpaceWatchKey.wasLow))
            #expect(defaults.object(forKey: SpaceWatchKey.lastNotified) as? Date == t0)
        }
    }

    @Test func stillLowQuietRunKeepsLastNotified() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(true, forKey: SpaceWatchKey.wasLow)
            defaults.set(t0, forKey: SpaceWatchKey.lastNotified)
            let notifier = FakeNotifier()
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { 14 * GB }, notifier: notifier,
                                               now: t0.addingTimeInterval(60))
            #expect(outcome == .quiet)
            #expect(await notifier.posts.isEmpty)
            #expect(defaults.bool(forKey: SpaceWatchKey.wasLow))
            #expect(defaults.object(forKey: SpaceWatchKey.lastNotified) as? Date == t0)
        }
    }

    @Test func recoveryWritesWasLowFalse() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(true, forKey: SpaceWatchKey.wasLow)
            defaults.set(t0, forKey: SpaceWatchKey.lastNotified)
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { 30 * GB }, notifier: FakeNotifier(),
                                               now: t0.addingTimeInterval(60))
            #expect(outcome == .enough)
            #expect(!defaults.bool(forKey: SpaceWatchKey.wasLow))
            #expect(defaults.object(forKey: SpaceWatchKey.lastNotified) as? Date == t0)
        }
    }

    @Test func failedPostRecordsNothing() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(false, forKey: SpaceWatchKey.wasLow)
            defaults.set(t0, forKey: SpaceWatchKey.lastNotified)
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { 14 * GB }, notifier: FakeNotifier(fails: true),
                                               now: t0.addingTimeInterval(99_999))
            #expect(outcome == .postFailed)
            #expect(!defaults.bool(forKey: SpaceWatchKey.wasLow))
            #expect(defaults.object(forKey: SpaceWatchKey.lastNotified) as? Date == t0)
        }
    }

    @Test func runUsesClampedThreshold() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(0, forKey: SpaceWatchKey.thresholdGB)
            let notifier = FakeNotifier()
            let outcome = await SpaceWatch.run(defaults: defaults, freeSpace: { 6 * GB }, notifier: notifier, now: t0)
            #expect(outcome == .enough)
            #expect(await notifier.posts.isEmpty)
        }
    }

    @Test func raisedThresholdNotifiesNextRun() async {
        await withDefaults { defaults in
            defaults.set(true, forKey: SpaceWatchKey.enabled)
            defaults.set(20, forKey: SpaceWatchKey.thresholdGB)
            let notifier = FakeNotifier()
            let first = await SpaceWatch.run(defaults: defaults, freeSpace: { 30 * GB }, notifier: notifier, now: t0)
            #expect(first == .enough)
            defaults.set(50, forKey: SpaceWatchKey.thresholdGB)
            let second = await SpaceWatch.run(defaults: defaults, freeSpace: { 30 * GB }, notifier: notifier,
                                              now: t0.addingTimeInterval(60))
            #expect(second == .notified)
            #expect(await notifier.posts.count == 1)
        }
    }
}
