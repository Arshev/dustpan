import SwiftUI

@main
struct DustpanApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window(Text("dustpan", bundle: .module), id: "main") {
            ContentView(model: model)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                HeaderView(model: model)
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
                count: model.trashRecords.count,
                confirm: { Task { await model.purgeTrash() } },
                cancel: { model.cancelPurge() })
        }
        .frame(minWidth: 520, minHeight: 560)
    }
}

struct SettingsView: View {
    @AppStorage(SettingsKey.staleAfterDays) private var staleAfterDays = 14
    @AppStorage(SettingsKey.checkPullRequests) private var checkPullRequests = true

    var body: some View {
        Form {
            Stepper(value: $staleAfterDays, in: 1...90) {
                Text("Idle after \(staleAfterDays) days", bundle: .module)
                    .monospacedDigit()
            }
            Toggle(isOn: $checkPullRequests) {
                Text("Check pull requests with gh", bundle: .module)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
