import SwiftUI

/// The whole app until Linux is on: one mark, one sentence, one button.
struct StartScreen: View {
    let model: LinuxModel
    let openSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var calm
    @Environment(\.horizontalSizeClass) private var width
    @State private var stuck = false
    /// The mark has opened all the way. A clear layer over the desktop would still cost a blend for every frame.
    @State private var gone = false

    private var state: LinuxModel.State { model.state }
    private var opened: Bool { state == .on }

    var body: some View {
        ZStack {
            TimelineView(.animation(paused: calm || !working)) { time in
                MarkScene(level: level, glow: glow, cursor: cursor(at: time.date), open: opened && !calm ? 1 : 0)
            }
            VStack(spacing: 0) {
                bar
                Spacer(minLength: 0)
                words
                    .frame(maxWidth: 860)
                    .padding(.horizontal, 24)
                    .padding(.bottom, width == .compact ? 24 : 56)
            }
            .opacity(opened ? 0 : 1)
            .animation(Theme.ease(0.16), value: opened)
        }
        .animation(Theme.ease(0.6), value: level)
        .animation(Theme.ease(0.6), value: glow)
        .animation(calm ? Theme.ease(0.28) : .easeIn(duration: 0.7), value: opened)
        .opacity(opened && (calm || gone) ? 0 : 1)
        .allowsHitTesting(!opened)
        .accessibilityHidden(opened)
        .task(id: opened) {
            gone = false
            guard opened, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            gone = true
        }
        .task(id: state == .shuttingDown) {
            stuck = false
            guard state == .shuttingDown, (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            stuck = true
        }
    }

    // MARK: The mark

    private var working: Bool {
        switch state {
        case .starting, .shuttingDown: true
        default: false
        }
    }

    /// How much of the R is filled in: all of it once Linux is installed.
    private var level: Double {
        switch state {
        case .notInstalled, .installFailed: 0
        case .installing(let progress): progress.fraction
        default: 1
        }
    }

    private var glow: Double {
        switch state {
        case .installFailed, .startFailed: 0
        case .shuttingDown: 0.4
        case .starting, .on: 1
        default: 0.8
        }
    }

    /// The stem of the R blinks like a terminal's cursor while Linux works.
    private func cursor(at time: Date) -> Double {
        guard working, !calm else { return 1 }
        let beat = time.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1)
        return 0.15 + 0.85 * min(1, max(0, abs(beat - 0.55) / 0.08 - 2.4))
    }

    // MARK: The words

    private var bar: some View {
        HStack(spacing: 10) {
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 48, height: 48)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glass(in: Circle())
            .hoverEffect(.lift)
            .accessibilityLabel("Settings")
        }
        .foregroundStyle(Theme.text)
        .padding(.horizontal, width == .compact ? 20 : 32)
        .padding(.top, width == .compact ? 8 : 20)
    }

    private var words: some View {
        VStack(spacing: 0) {
            Text(headline)
                .font(Theme.font(width == .compact ? 48 : 80, 800, relativeTo: .largeTitle))
                .tracking(width == .compact ? -2 : -3.6)
                .foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(Theme.font(19, 450, relativeTo: .title3))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560)
                .padding(.top, 12)
            // The same height in every state, so the headline keeps its place.
            ZStack { actions }
                .frame(minHeight: 112, alignment: .bottom)
                .padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .id(kind)
        .transition(.opacity)
        .animation(Theme.ease(0.28), value: kind)
    }

    /// The state without its numbers: words change with this, not with every megabyte.
    private var kind: Int {
        switch state {
        case .notInstalled: 0
        case .installing: 1
        case .installFailed: 2
        case .off: 3
        case .starting: 4
        case .on: 5
        case .shuttingDown: 6
        case .startFailed: 7
        }
    }

    private var headline: LocalizedStringKey {
        switch state {
        case .notInstalled: "Put Linux on your \(Device.name)"
        case .installing: "Installing Linux"
        case .installFailed: "Linux isn’t installed"
        case .off: "Linux is ready"
        case .starting, .on: "Starting Linux"
        case .shuttingDown: "Shutting down"
        case .startFailed: "Linux didn’t start"
        }
    }

    private var detail: String {
        switch state {
        case .notInstalled(let received) where received > 0:
            "\(ByteText.string(received)) of \(ByteText.string(model.downloadBytes)) is already here."
        case .notInstalled:
            "A \(ByteText.string(model.downloadBytes)) download. It needs \(OmarchyInstaller.setupGiB) GB of free space."
        case .installing(let progress): progress.sentence
        case .installFailed(let reason), .startFailed(let reason): reason
        case .off: "Tap Start to open your desktop."
        case .starting, .on: "This takes a moment."
        case .shuttingDown: stuck ? "This is taking longer than usual." : "Saving everything first."
        }
    }

    @ViewBuilder private var actions: some View {
        switch state {
        case .notInstalled(let received):
            Button(received > 0 ? "Carry on" : "Install") { model.install() }.buttonStyle(PillButtonStyle())
        case .installing:
            Button("Cancel") { model.cancelInstall() }.buttonStyle(QuietButtonStyle())
        case .installFailed:
            Button("Try again") { model.install() }.buttonStyle(PillButtonStyle())
        case .off:
            Button("Start") { model.start() }.buttonStyle(PillButtonStyle()).keyboardShortcut(.defaultAction)
        case .startFailed:
            if model.approvalExpired {
                Button("Approve again") { model.approveAgain() }.buttonStyle(PillButtonStyle())
            } else {
                Button("Try again") { model.start() }.buttonStyle(PillButtonStyle())
            }
        case .shuttingDown where stuck:
            Button("Turn off now") { model.forceStop() }.buttonStyle(QuietButtonStyle())
        case .starting, .on, .shuttingDown:
            Color.clear.frame(height: 1)
        }
    }
}

extension OmarchyInstaller.Progress {
    /// Of the whole installation. Downloading is most of it.
    var fraction: Double {
        switch self {
        case .preparing: 0
        case .downloading(let received, let total): 0.75 * Double(received) / Double(max(total, 1))
        case .importing(let part): 0.75 * part
        case .verifying(let part): 0.75 + 0.05 * part
        case .extracting(let part): 0.8 + 0.08 * part
        case .disk(let part): 0.88 + 0.12 * part
        }
    }

    var sentence: String {
        switch self {
        case .preparing: "Getting ready. Keep Rove open."
        case .downloading(let received, let total):
            "\(ByteText.string(received)) of \(ByteText.string(total)). Keep Rove open."
        case .importing, .verifying: "Checking the download. Keep Rove open."
        case .extracting, .disk: "Nearly there. Keep Rove open."
        }
    }
}
