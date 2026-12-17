import DustpanCore
import Foundation
import UserNotifications

/// Posts the low disk space notification. It does not ask for authorization: the app does that when the toggle is
/// turned on, and without it the post simply fails.
struct LiveNotifier: SpaceWatchNotifying {
    static let identifier = "space-watch.low"

    func post(free: Int64, threshold: Int64) async throws {
        let freeText = Self.formatted(free)
        let thresholdText = Self.formatted(threshold)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Low disk space", bundle: .module)
        // One line: scripts/check-localization.sh and LocalizationKeysTests read a call and its bundle together.
        content.body = String(localized: "Free: \(freeText), less than \(thresholdText). Open dustpan to see what you can free.", bundle: .module)
        content.sound = nil
        let request = UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }

    private static func formatted(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
