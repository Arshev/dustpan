import SwiftUI

struct CleanBarView: View {
    let bytes: Int64
    var isUpperBound = false
    let isCleaning: Bool
    /// nil when cleaning is not possible now (nothing selected, or not on the results): the button stays inactive.
    let action: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            action?()
        } label: {
            Group {
                if isCleaning {
                    Text("Cleaning…", bundle: .module)
                } else {
                    if isUpperBound {
                        Text("Clean up to \(formattedBytes(bytes))", bundle: .module)
                    } else {
                        Text("Clean \(formattedBytes(bytes))", bundle: .module)
                    }
                }
            }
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
