import Foundation

/// UserDefaults keys shared by the app (settings) and the background helper (state).
public enum SpaceWatchKey {
    public static let enabled = "spaceWatchEnabled"
    public static let thresholdGB = "spaceWatchThresholdGB"
    public static let lastNotified = "spaceWatchLastNotified"
    public static let wasLow = "spaceWatchWasLow"
    /// The one notification identifier: the helper posts it, the app recognises the click by it.
    public static let notificationIdentifier = "space-watch.low"
}

public enum SpaceWatchThreshold {
    public static let defaultGB = 20
    public static let range = 5...500
    public static let step = 5

    /// A stored value clamped to `range`; anything that is not an integer (nil, string, Bool) is `defaultGB`.
    public static func clampedGB(_ stored: Any?) -> Int {
        let value: Int
        if let number = stored as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), let int = stored as? Int else { return defaultGB }
            value = int
        } else {
            return defaultGB
        }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// The threshold both the helper and Settings use: clamped, then rounded down to `step` (37 becomes 35).
    public static func effectiveGB(_ stored: Any?) -> Int {
        max(range.lowerBound, clampedGB(stored) / step * step)
    }

    public static func bytes(gb: Int) -> Int64 { Int64(gb) * 1_000_000_000 }
}

public struct SpaceWatchState: Equatable, Sendable {
    public var wasLow: Bool
    public var lastNotified: Date?

    public init(wasLow: Bool, lastNotified: Date?) {
        self.wasLow = wasLow
        self.lastNotified = lastNotified
    }
}

public enum SpaceWatchRule {
    public static let reminderInterval: TimeInterval = 10_800

    public static func decide(free: Int64, threshold: Int64, state: SpaceWatchState, now: Date) -> (notify: Bool, state: SpaceWatchState) {
        guard free < threshold else {
            return (false, SpaceWatchState(wasLow: false, lastNotified: state.lastNotified))
        }
        let due: Bool
        if !state.wasLow {
            due = true
        } else if let last = state.lastNotified, last <= now {
            due = now.timeIntervalSince(last) >= reminderInterval
        } else {
            due = true
        }
        return due
            ? (true, SpaceWatchState(wasLow: true, lastNotified: now))
            : (false, SpaceWatchState(wasLow: true, lastNotified: state.lastNotified))
    }
}

public protocol SpaceWatchNotifying: Sendable {
    func post(free: Int64, threshold: Int64) async throws
}

public enum SpaceWatchOutcome: Equatable, Sendable {
    case disabled, unreadable, enough, quiet, notified, postFailed
}

public enum SpaceWatch {
    public static func run(defaults: UserDefaults, freeSpace: @Sendable () throws -> Int64,
                           notifier: any SpaceWatchNotifying, now: Date) async -> SpaceWatchOutcome {
        guard defaults.bool(forKey: SpaceWatchKey.enabled) else { return .disabled }
        guard let free = try? freeSpace() else { return .unreadable }

        let threshold = SpaceWatchThreshold.bytes(gb: SpaceWatchThreshold.effectiveGB(defaults.object(forKey: SpaceWatchKey.thresholdGB)))
        let state = SpaceWatchState(wasLow: defaults.bool(forKey: SpaceWatchKey.wasLow),
                                    lastNotified: defaults.object(forKey: SpaceWatchKey.lastNotified) as? Date)
        let decision = SpaceWatchRule.decide(free: free, threshold: threshold, state: state, now: now)

        if decision.notify {
            do { try await notifier.post(free: free, threshold: threshold) } catch { return .postFailed }
            defaults.set(decision.state.wasLow, forKey: SpaceWatchKey.wasLow)
            defaults.set(decision.state.lastNotified, forKey: SpaceWatchKey.lastNotified)
            return .notified
        }
        defaults.set(decision.state.wasLow, forKey: SpaceWatchKey.wasLow)
        return free < threshold ? .quiet : .enough
    }
}
