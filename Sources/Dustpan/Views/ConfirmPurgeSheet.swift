import SwiftUI

/// The "for good" question before dustpan's own objects are removed from the Trash. "Cancel" removes nothing.
/// A sheet, not a `.confirmationDialog`: a dialog's buttons set the model-driven flag to false before the confirm
/// action's `Task` runs, and the model refuses to purge unless its window is still open. A sheet's buttons do not
/// dismiss it; the model closes it.
struct ConfirmPurgeSheet: View {
    let count: Int
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("Delete from the Trash for good?", bundle: .module)
                        .font(.title3.weight(.semibold))
                }
                Text("\(count) items dustpan moved to the Trash will be deleted. Nothing else in the Trash is touched.", bundle: .module)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(22)

            Divider()

            HStack(spacing: 10) {
                Spacer()
                Button(role: .cancel, action: cancel) {
                    Text("Cancel", bundle: .module).frame(minWidth: 70)
                }
                .keyboardShortcut(.cancelAction)
                Button(role: .destructive, action: confirm) {
                    Text("Delete", bundle: .module).frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
            .controlSize(.large)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
        .frame(width: 420)
    }
}
