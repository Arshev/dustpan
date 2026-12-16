import DustpanCore
import SwiftUI

/// The "for good" question before dustpan's own objects are removed from the Trash: it names every one of them with
/// its size, as `ConfirmCleanSheet` names what cannot be undone. "Cancel" removes nothing.
/// A sheet, not a `.confirmationDialog`: a dialog's buttons set the model-driven flag to false before the confirm
/// action's `Task` runs, and the model refuses to purge unless its window is still open. A sheet's buttons do not
/// dismiss it; the model closes it.
struct ConfirmPurgeSheet: View {
    /// Taken when the sheet opens: the model's own records shrink once the purge ran, while the sheet still fades out.
    @State private var records: [TrashRecord]
    let confirm: () -> Void
    let cancel: () -> Void

    init(records: [TrashRecord], confirm: @escaping () -> Void, cancel: @escaping () -> Void) {
        _records = State(initialValue: records)
        self.confirm = confirm
        self.cancel = cancel
    }

    private var total: Int64 { records.reduce(0) { $0 + $1.bytes } }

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
                Text("\(records.count) items dustpan moved to the Trash will be deleted. Nothing else in the Trash is touched.", bundle: .module)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .top], 22)
            .padding(.bottom, 14)

            Divider()

            details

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

    /// Every object with its size, scrolling when long; then the total.
    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(records.enumerated()), id: \.offset) { _, record in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(verbatim: record.title)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Text(verbatim: record.path.path(percentEncoded: false)))
                            Spacer(minLength: 8)
                            Text(verbatim: formattedBytes(record.bytes))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .frame(minWidth: 56, alignment: .trailing)
                        }
                    }
                }
                .padding(.leading, 2)
                Divider()
                HStack {
                    Spacer()
                    Text("Total \(formattedBytes(total))", bundle: .module)
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}
