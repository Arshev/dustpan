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
                WorktreeCardView(model: model)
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
            // Cleaning is wired in a later task; until then the button is shown inactive.
            CleanBarView(bytes: model.selectedBytes, action: nil)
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
