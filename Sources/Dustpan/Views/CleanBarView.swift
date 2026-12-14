import SwiftUI

struct CleanBarView: View {
    let bytes: Int64
    /// nil when there is nothing selected (or, until cleaning is wired, always): the button stays visible but inactive.
    let action: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            action?()
        } label: {
            Text("Clean \(formattedBytes(bytes))", bundle: .module)
                .monospacedDigit()
                .contentTransition(reduceMotion ? .opacity : .numericText())
                .frame(minWidth: 180)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(action == nil)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
