import DustpanCore
import Foundation

// The hourly launchd helper: reads the free space once, posts at most one notification, exits. Inside the app
// bundle `UserDefaults.standard` is the app's own domain, which is where the toggle and the threshold live.
let outcome = await SpaceWatch.run(
    defaults: .standard,
    freeSpace: { try FreeSpace.available(at: .homeDirectory) },
    notifier: LiveNotifier(),
    now: Date())
_ = outcome
exit(0)
