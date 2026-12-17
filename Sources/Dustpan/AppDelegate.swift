import AppKit
import UserNotifications

/// Receives the click on the low space notification (posted by the helper under dustpan's bundle id).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    static let spaceWatchIdentifier = "space-watch.low"

    /// Set by the main window once it exists. A click that launched the app arrives first and waits here.
    var onSpaceWatchClick: (@MainActor () -> Void)? {
        didSet { if onSpaceWatchClick != nil, clickPending { clickPending = false; onSpaceWatchClick?() } }
    }
    private var clickPending = false

    // Before launch finishes, so a click that launched the app is delivered.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.notification.request.identifier == Self.spaceWatchIdentifier,
            response.actionIdentifier == UNNotificationDefaultActionIdentifier
        else { return }
        handleSpaceWatchClick()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    private func handleSpaceWatchClick() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.canBecomeMain {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            break
        }
        if let onSpaceWatchClick { onSpaceWatchClick() } else { clickPending = true }
    }
}
