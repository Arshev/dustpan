import DustpanCore
import SwiftUI

struct HeaderView: View {
    let model: AppModel
    var updates: UpdateModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isScanning: Bool { model.phase == .scanning }
    /// No scan while cleaning: the cleanup rescans by itself when it is done.
    private var isBusy: Bool { isScanning || model.phase == .cleaning }

    var body: some View {
        VStack(spacing: 22) {
            VStack(alignment: .trailing, spacing: 8) {
                topBar
                if let release = updates?.banner, let updates { updateBanner(release, updates) }
                if model.appDataPending { appDataPendingNote }
            }

            VStack(spacing: 16) {
                ScanRing(phase: model.phase)
                    .frame(width: 128, height: 128)

                // Reserves its line before the first scan so the layout does not jump.
                Text("Can free up to \(formattedBytes(model.freeableBytes))", bundle: .module)
                    .font(.title3.weight(.medium))
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText())
                    .opacity(model.report == nil ? 0 : 1)

                Button {
                    Task { await model.scan() }
                } label: {
                    Group {
                        if isScanning {
                            Text("Scanning…", bundle: .module)
                        } else {
                            Text("Scan", bundle: .module)
                        }
                    }
                    .frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut("r", modifiers: .command)
                .disabled(isBusy)
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("dustpan", bundle: .module)
                .font(.title2.weight(.semibold))
            Spacer()
            Label {
                Text("Free: \(formattedBytes(model.freeBytes))", bundle: .module)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText())
            } icon: {
                Image(systemName: "internaldrive").accessibilityHidden(true)
            }
            .foregroundStyle(.secondary)
            SettingsLink {
                Label {
                    Text("Settings", bundle: .module)
                } icon: {
                    Image(systemName: "gearshape")
                }
                .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .padding(.leading, 6)
        }
    }

    /// A newer release exists. The tooltip names the command for people who installed with Homebrew.
    private func updateBanner(_ release: LatestRelease, _ updates: UpdateModel) -> some View {
        HStack(spacing: 10) {
            Label {
                Text("dustpan \(release.version.description) is out", bundle: .module)
            } icon: {
                Image(systemName: "arrow.down.circle").accessibilityHidden(true)
            }
            Button { updates.download() } label: { Text("Download", bundle: .module) }
                .buttonStyle(.link)
            Button { updates.hide() } label: { Text("Hide", bundle: .module) }
                .buttonStyle(.borderless)
        }
        .font(.callout)
        .help(Self.brewCommand)
    }

    private static let brewCommand: String = "brew upgrade --cask dustpan"

    /// Reads inside other apps' folders wait for the user's answer to macOS, so the scan left them out.
    private var appDataPendingNote: some View {
        Label {
            Text("macOS is asking whether dustpan may read other apps' data. Answer the prompt, then scan again.", bundle: .module)
        } icon: {
            Image(systemName: "hand.raised").accessibilityHidden(true)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An indeterminate ring: an arc circles the track while scanning and the ring closes on results.
private struct ScanRing: View {
    let phase: AppModel.Phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let lineWidth: CGFloat = 7
    private static let turnSeconds = 1.1

    /// The ring also turns while cleaning.
    private var isScanning: Bool { phase == .scanning || phase == .cleaning }
    private var hasResults: Bool { phase == .results }

    var body: some View {
        ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: lineWidth)

            // Results: the ring closes once around.
            Circle()
                .trim(from: 0, to: hasResults ? 1 : 0)
                .stroke(.tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .opacity(hasResults ? 1 : 0)
                .animation(reduceMotion ? .easeInOut(duration: 0.3) : .spring(duration: 0.9, bounce: 0.15), value: hasResults)

            if reduceMotion {
                // No spinning: the track lights up while scanning.
                Circle()
                    .stroke(.tint.opacity(0.45), lineWidth: lineWidth)
                    .opacity(isScanning ? 1 : 0)
                    .animation(.easeInOut(duration: 0.3), value: isScanning)
            } else {
                TimelineView(.animation(paused: !isScanning)) { context in
                    let turn = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.turnSeconds) / Self.turnSeconds
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(.tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(turn * 360))
                }
                .opacity(isScanning ? 1 : 0)
                .animation(.easeInOut(duration: 0.25), value: isScanning)
            }

            Image(systemName: hasResults ? "checkmark" : "sparkles")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(hasResults ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth, value: hasResults)
        }
        .padding(lineWidth / 2)
        .accessibilityHidden(true)
    }
}
