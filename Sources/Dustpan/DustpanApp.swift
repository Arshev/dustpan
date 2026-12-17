import DustpanCore
import SwiftUI

@main
struct DustpanApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var model = AppModel()
    @State private var updates = UpdateModel()
    @State private var spaceWatch = SpaceWatchModel(
        agent: LiveSpaceWatchAgent(), permission: LiveNotificationPermission())
    /// The notice the alert shows. It outlives `updates.notice` (reset on dismissal) so the closing alert keeps its text.
    @State private var presentedNotice: UpdateModel.Notice?

    private var noticeShown: Binding<Bool> {
        Binding(get: { updates.notice != nil }, set: { if !$0 { updates.notice = nil } })
    }

    private static func title(of notice: UpdateModel.Notice?) -> Text {
        switch notice {
        case .upToDate: Text("You're up to date", bundle: .module)
        case .failed: Text("Couldn't check for updates", bundle: .module)
        case nil: Text(verbatim: "")  // never shown: the alert is presented only with a notice
        }
    }

    private static func message(of notice: UpdateModel.Notice) -> Text {
        switch notice {
        case .upToDate(let version): Text("dustpan \(version) is the latest version.", bundle: .module)
        case .failed(.network(let reason)): Text(verbatim: reason)
        case .failed(.httpStatus(let status)): Text("GitHub answered with HTTP \(status).", bundle: .module)
        case .failed(.unreadable): Text("GitHub's answer could not be read.", bundle: .module)
        case .failed(.unknownVersion): Text("This build has no version number.", bundle: .module)
        }
    }

    var body: some Scene {
        Window(Text("dustpan", bundle: .module), id: "main") {
            ContentView(model: model, updates: updates)
                .task {
                    // openWindow brings the main window forward, or opens it again if the user closed it.
                    appDelegate.onSpaceWatchClick = { [model, openWindow] in
                        openWindow(id: "main")
                        Task { await model.scanFromNotification() }
                    }
                    await updates.checkAtLaunch()
                }
                .onChange(of: updates.notice) { _, new in if let new { presentedNotice = new } }
                .alert(
                    Self.title(of: presentedNotice), isPresented: noticeShown, presenting: presentedNotice,
                    actions: { _ in }, message: { Self.message(of: $0) })
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button { Task { await updates.checkNow() } } label: { Text("Check for Updates…", bundle: .module) }
                    .disabled(updates.isChecking)
            }
        }
        .defaultSize(width: 640, height: 720)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView(spaceWatch: spaceWatch)
        }
    }
}

struct ContentView: View {
    let model: AppModel
    var updates: UpdateModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                HeaderView(model: model, updates: updates)
                if let summary = model.cleanupSummary {
                    CleanupResultView(
                        summary: summary, items: model.cleanedItems, files: model.cleanedFiles, home: model.home,
                        purgeableBytes: model.purgeableBytes, askToPurge: { model.askToPurgeTrash() })
                        .transition(.opacity)
                }
                FileCardView(model: model, section: .junk)
                FileCardView(model: model, section: .developer)
                AppsCardView(model: model)
                WorktreeCardView(model: model)
                DatabaseCardView(model: model)
            }
            .padding(.horizontal, 32)
            .padding(.top, 20)
            .padding(.bottom, 28)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .animation(
                reduceMotion ? .easeInOut(duration: 0.25) : .spring(duration: 0.5, bounce: 0.15),
                value: model.phase)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CleanBarView(
                bytes: model.selectedBytes, isUpperBound: model.selectedBytesIsUpperBound,
                isCleaning: model.phase == .cleaning,
                action: model.phase == .results && model.hasSelection
                    ? { Task { await model.clean() } } : nil)
        }
        .sheet(
            isPresented: Binding(
                get: { model.isConfirming },
                set: { if !$0 { model.cancelClean() } })
        ) {
            ConfirmCleanSheet(
                items: model.pendingConfirmation, databases: model.pendingDatabases, files: model.pendingFiles,
                confirm: { Task { await model.confirmClean() } },
                cancel: { model.cancelClean() })
        }
        .sheet(
            isPresented: Binding(
                get: { model.isConfirmingPurge },
                set: { if !$0 { model.cancelPurge() } })
        ) {
            ConfirmPurgeSheet(
                records: model.trashRecords,
                confirm: { Task { await model.purgeTrash() } },
                cancel: { model.cancelPurge() })
        }
        .frame(minWidth: 520, minHeight: 560)
    }
}

struct SettingsView: View {
    @Bindable var spaceWatch: SpaceWatchModel
    @AppStorage(SettingsKey.staleAfterDays) private var staleAfterDays = 14
    @AppStorage(SettingsKey.checkPullRequests) private var checkPullRequests = true
    @AppStorage(SettingsKey.checkForUpdates) private var checkForUpdates = true

    var body: some View {
        Form {
            Stepper(value: $staleAfterDays, in: 1...90) {
                Text("Idle after \(staleAfterDays) days", bundle: .module)
                    .monospacedDigit()
            }
            Toggle(isOn: $checkPullRequests) {
                Text("Check pull requests with gh", bundle: .module)
            }
            Toggle(isOn: $checkForUpdates) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check for updates automatically", bundle: .module)
                    Text("At launch, at most once a day, dustpan asks GitHub for the latest version. Nothing else is sent.", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(
                isOn: Binding(get: { spaceWatch.isOn }, set: { on in Task { await spaceWatch.setOn(on) } })
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Warn when disk space is low", bundle: .module)
                    Text("Once an hour, a small helper checks free space on your home volume and notifies you. It deletes nothing and sends nothing.", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Stepper(value: $spaceWatch.thresholdGB, in: SpaceWatchThreshold.range, step: SpaceWatchThreshold.step) {
                Text("Below \(spaceWatch.thresholdGB) GB", bundle: .module)
                    .monospacedDigit()
            }
            .disabled(!spaceWatch.isOn)
            if let problem = spaceWatch.problem { SpaceWatchProblemRow(problem: problem, model: spaceWatch) }
        }
        .task { await spaceWatch.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await spaceWatch.refresh() }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The one thing that keeps the warning from working, with the button that opens the pane that fixes it.
private struct SpaceWatchProblemRow: View {
    let problem: SpaceWatchModel.Problem
    let model: SpaceWatchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            message
                .font(.caption)
                .foregroundStyle(.secondary)
            if problem != .unavailable {
                Button { model.openSystemSettings(for: problem) } label: {
                    Text("Open System Settings", bundle: .module)
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder private var message: some View {
        switch problem {
        case .needsApproval: Text("Allow dustpan in System Settings → Login Items", bundle: .module)
        case .notificationsOff: Text("Notifications for dustpan are off in System Settings", bundle: .module)
        case .unavailable: Text("Not available in this build", bundle: .module)
        }
    }
}
