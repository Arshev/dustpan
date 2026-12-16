import DustpanCore
import SwiftUI

/// One application: its icon, name, version, when it was last opened, why it cannot be removed or what removing it
/// asks for, and the size of its package; it expands into its leftovers. A running application offers to quit.
struct AppRowView: View {
    let app: AppItem
    let isSelected: Bool
    /// The leftovers selected anywhere: only this application's count, and only while it is selected.
    let selectedLeftovers: Set<URL>
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let toggle: () -> Void
    let toggleLeftover: (URL) -> Void
    let quit: () -> Void
    @Environment(\.appIcon) private var appIcon
    @Environment(\.fixedNow) private var fixedNow

    private var badges: [AppBadge] { app.badges.sorted { $0.rank < $1.rank } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                expander

                Toggle(isOn: Binding(get: { isSelected }, set: { _ in toggle() })) {
                    HStack(spacing: 10) {
                        Image(nsImage: appIcon(app.id))
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 32, height: 32)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            // The name is what the user judges by: when the badges leave it no room, they go under
                            // it (badges never shrink, so on one line they would squeeze the name away).
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 6) {
                                    name.fixedSize()
                                    badgeViews
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    // Even in a narrow window a few letters of it stay.
                                    name.frame(minWidth: 72, alignment: .leading)
                                    HStack(spacing: 6) { badgeViews }
                                }
                            }
                            details
                        }
                    }
                    .padding(.leading, 4)
                }
                .toggleStyle(.checkbox)
                .disabled(!app.selectable)

                if app.badges.contains(.running) {
                    Button(action: quit) {
                        Text("Quit", bundle: .module)
                    }
                    .controlSize(.small)
                }

                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 2) {
                    sizeText(app.bundleSize, upperBound: app.bundleSizeIsUpperBound)
                        .monospacedDigit()
                    if !app.leftovers.isEmpty {
                        Text("+ \(app.leftovers.count) leftovers", bundle: .module)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            .help(Text(verbatim: app.id.path(percentEncoded: false)))

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(app.leftovers) { leftover in
                        Divider().padding(.leading, 74)
                        LeftoverRowView(
                            leftover: leftover, appSelected: isSelected,
                            isSelected: isSelected && selectedLeftovers.contains(leftover.id),
                            toggle: { toggleLeftover(leftover.id) })
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private var name: some View {
        Text(verbatim: app.info.name)
            .font(.body.weight(.medium))
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private var badgeViews: some View {
        ForEach(badges, id: \.self) { AppBadgeView(badge: $0) }
    }

    /// The chevron; an application without leftovers keeps its place so the rows line up.
    @ViewBuilder private var expander: some View {
        let chevron = Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .frame(width: 16, height: 16)
        if app.leftovers.isEmpty {
            chevron.hidden()
        } else {
            Button(action: toggleExpanded) { chevron.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: app.info.name))
        }
    }

    /// "Version 2.4.1 · Opened 40 days ago". Spotlight may not know the date: then the application was never seen
    /// opened.
    private var details: some View {
        HStack(spacing: 6) {
            if let version = app.info.version, !version.isEmpty {
                Text("Version \(version)", bundle: .module)
                Text(verbatim: "·").accessibilityHidden(true)
            }
            if let lastUsed = app.lastUsed {
                let days = calendarDaysSince(lastUsed, now: fixedNow ?? Date())
                if days <= 0 {
                    Text("Opened today", bundle: .module)
                } else {
                    Text("Opened \(days) days ago", bundle: .module)
                }
            } else {
                Text("Never opened", bundle: .module)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
    }
}

/// A leftover of an expanded application: its path from `~/Library`, why it is not chosen with the application, its
/// size. Its checkbox works only while the application is selected.
private struct LeftoverRowView: View {
    let leftover: AppLeftover
    let appSelected: Bool
    let isSelected: Bool
    let toggle: () -> Void

    private var item: FileItem { leftover.item }

    private var title: some View {
        Text(verbatim: item.title)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder private var badges: some View {
        if item.badges.contains(.inUse) {
            BadgeCapsule(symbol: "circle.fill", tone: .busy) { Text("in use", bundle: .module) }
        }
        ForEach(leftover.badges.sorted { $0.rank < $1.rank }, id: \.self) { LeftoverBadgeView(badge: $0) }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Toggle(isOn: Binding(get: { isSelected }, set: { _ in toggle() })) {
                // The path is what the user judges by: when the badges leave it no room, they go under it.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        title.fixedSize()
                        badges
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        title
                        HStack(spacing: 6) { badges }
                    }
                }
                .padding(.leading, 4)
            }
            .toggleStyle(.checkbox)
            .disabled(!appSelected || !item.selectable)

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

private struct AppBadgeView: View {
    let badge: AppBadge

    var body: some View {
        switch badge {
        case .running:
            BadgeCapsule(symbol: "play.fill", tone: .busy) { Text("running", bundle: .module) }
        case .inUse:
            BadgeCapsule(symbol: "circle.fill", tone: .busy) { Text("in use", bundle: .module) }
        case .needsAdmin:
            BadgeCapsule(symbol: "lock.fill", tone: .neutral) { Text("asks for a password", bundle: .module) }
        }
    }
}

private struct LeftoverBadgeView: View {
    let badge: LeftoverBadge

    var body: some View {
        switch badge {
        case .mayBeShared:
            BadgeCapsule(symbol: "person.2", tone: .warning) { Text("may be shared", bundle: .module) }
        case .mayBelongToAnotherApp:
            BadgeCapsule(symbol: "questionmark.circle", tone: .warning) {
                Text("may belong to another app", bundle: .module)
            }
        }
    }
}

extension AppBadge {
    /// What blocks the removal first, then what it asks for.
    fileprivate var rank: Int {
        switch self {
        case .running: 0
        case .inUse: 1
        case .needsAdmin: 2
        }
    }
}

extension LeftoverBadge {
    fileprivate var rank: Int {
        switch self {
        case .mayBelongToAnotherApp: 0
        case .mayBeShared: 1
        }
    }
}
