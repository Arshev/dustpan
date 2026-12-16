import DustpanCore
import SwiftUI

/// One group of a Junk or Development card: a checkbox for the whole group (mixed when only some are selected),
/// how many are selected and the size; it expands into its items.
struct FileGroupRowView: View {
    let model: AppModel
    let group: FileGroup
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [FileItem] { model.fileItems(in: group) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Button(action: toggleExpanded) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(group.title)

                Toggle(sources: groupSources, isOn: \.self) {
                    HStack(spacing: 8) {
                        Image(systemName: group.symbol)
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        group.title
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }
                .toggleStyle(.checkbox)
                // Enabled while it can select something, or clear a hand-picked item.
                .disabled(model.groupSelectableIDs(in: group).isEmpty && model.selectedCount(in: group) == 0)

                Spacer(minLength: 12)

                Button(action: toggleExpanded) {
                    HStack(spacing: 12) {
                        Text("\(model.selectedCount(in: group)) of \(items.count) selected", bundle: .module)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .opacity : .numericText())
                        Text(verbatim: formattedBytes(model.groupSize(group)))
                            .monospacedDigit()
                            .frame(minWidth: 64, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 16)

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        Divider().padding(.leading, 74)
                        FileItemRowView(
                            item: item, isSelected: model.fileSelection.contains(item.id),
                            toggle: { model.toggleFile(item.id) })
                    }
                }
                .transition(.opacity)
            }
        }
    }

    /// Two bindings make the checkbox show mixed: "all selected" and "any selected". Clicking sets both; only the
    /// first acts, through the model's group toggle (on: deselect all; otherwise select all it may).
    private var groupSources: [Binding<Bool>] {
        let state = model.groupState(group)
        return [
            Binding(get: { state == .on }, set: { _ in model.toggleGroup(group) }),
            Binding(get: { state != .off }, set: { _ in }),
        ]
    }
}

/// An item inside an expanded group.
private struct FileItemRowView: View {
    let item: FileItem
    let isSelected: Bool
    let toggle: () -> Void

    private var badges: [FileBadge] { item.badges.sorted { $0.rank < $1.rank } }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Toggle(isOn: Binding(get: { isSelected }, set: { _ in toggle() })) {
                HStack(spacing: 6) {
                    Text(verbatim: item.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    ForEach(badges, id: \.self) { FileBadgeView(badge: $0) }
                }
                .padding(.leading, 4)
            }
            .toggleStyle(.checkbox)
            .disabled(!item.selectable)

            Spacer(minLength: 12)

            sizeText(item.size, upperBound: item.sizeIsUpperBound)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.vertical, 8)
        .padding(.leading, 74)
        .padding(.trailing, 16)
        .help(Text(verbatim: item.id.path(percentEncoded: false)))
    }
}

private struct FileBadgeView: View {
    let badge: FileBadge

    var body: some View {
        BadgeCapsule(symbol: badge.symbol, tone: badge.tone) { label }
    }

    @ViewBuilder private var label: some View {
        switch badge {
        case .inUse: Text("in use", bundle: .module)
        case .recent: Text("recent", bundle: .module)
        case .keepsAppsWorking: Text("apps need it", bundle: .module)
        case .system: Text("system", bundle: .module)
        case .irreversible: Text("irreversible", bundle: .module)
        case .truncates: Text("will be emptied", bundle: .module)
        case .runtimeNotMounted: Text("runtime not mounted", bundle: .module)
        }
    }
}

extension FileBadge {
    /// Display order: what blocks the cleanup first, then what cleaning does, then why it is not preselected.
    fileprivate var rank: Int {
        switch self {
        case .inUse: 0
        case .irreversible: 1
        case .truncates: 2
        case .keepsAppsWorking: 3
        case .runtimeNotMounted: 4
        case .system: 5
        case .recent: 6
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .inUse: "circle.fill"
        case .recent: "clock"
        case .keepsAppsWorking: "app.badge"
        case .system: "gearshape"
        case .irreversible: "exclamationmark.triangle.fill"
        case .truncates: "scissors"
        case .runtimeNotMounted: "externaldrive.badge.questionmark"
        }
    }

    fileprivate var tone: BadgeTone {
        switch self {
        case .inUse: .busy
        case .irreversible, .keepsAppsWorking: .warning
        case .recent, .system, .truncates, .runtimeNotMounted: .neutral
        }
    }
}

extension FileGroup {
    var title: Text {
        switch self {
        case .appCaches: Text("App caches", bundle: .module)
        case .containerCaches: Text("Container caches", bundle: .module)
        case .userCaches: Text("User caches", bundle: .module)
        case .logs: Text("Logs", bundle: .module)
        case .installers: Text("Installers", bundle: .module)
        case .xcodeDerivedData: Text("Xcode DerivedData", bundle: .module)
        case .xcodeArchives: Text("Xcode Archives", bundle: .module)
        case .xcodeDeviceSupport: Text("Device Support", bundle: .module)
        case .simulators: Text("Simulators", bundle: .module)
        case .packageCaches: Text("Package caches", bundle: .module)
        case .projectDependencies: Text("Project dependencies", bundle: .module)
        case .projectJunk: Text("Project junk", bundle: .module)
        case .projectLogs: Text("Project logs", bundle: .module)
        // Docker is a line of its own, never a group with items.
        case .docker: Text(verbatim: "Docker")
        case .appLeftovers: Text("App leftovers", bundle: .module)
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .appCaches: "square.stack.3d.up"
        case .containerCaches: "shippingbox"
        case .userCaches: "person.crop.circle"
        case .logs: "doc.text"
        case .installers: "arrow.down.circle"
        case .xcodeDerivedData: "hammer"
        case .xcodeArchives: "archivebox"
        case .xcodeDeviceSupport: "iphone"
        case .simulators: "ipad.and.iphone"
        case .packageCaches: "cube"
        case .projectDependencies: "folder.badge.gearshape"
        case .projectJunk: "trash"
        case .projectLogs: "doc.plaintext"
        case .docker: "shippingbox"
        case .appLeftovers: "doc.on.doc"
        }
    }
}
