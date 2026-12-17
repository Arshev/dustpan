import SwiftUI

@main
struct DustpanApp: App {
    @State private var model = AppModel()
    @State private var updates = UpdateModel()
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
                .task { await updates.checkAtLaunch() }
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
            SettingsView()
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
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
