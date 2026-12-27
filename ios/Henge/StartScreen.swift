import SwiftUI

/// The whole app until Linux is on: one picture, one sentence, one button.
/// Pulling the sun up starts Linux as the button does.
struct StartScreen: View {
    let model: LinuxModel
    let openSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var calm
    @Environment(\.horizontalSizeClass) private var width
    @AppStorage(LinuxModel.developerKey) private var developer = false
    /// Where the finger holds the sun, while it does.
    @State private var held: Double?
    /// The sun creeps up while Linux starts. It has no number to show, so it shows none.
    @State private var climbed = 0.0
    @State private var stuck = false
    /// The sea's place when it last came to rest, and since when it has been moving.
    @State private var sea = 0.0
    @State private var movingSince: Date?

    private var state: LinuxModel.State { model.state }

    var body: some View {
        ZStack {
            GeometryReader { screen in
                scene
                    .contentShape(Rectangle())
                    .gesture(pull(in: screen.size), including: state == .off ? .all : .none)
            }
            .ignoresSafeArea()
            VStack(spacing: 0) {
                bar
                Spacer(minLength: 0)
                words
                    .frame(maxWidth: 860)
                    .padding(.horizontal, 24)
                    .padding(.bottom, width == .compact ? 24 : 56)
            }
            .opacity(state == .on ? 0 : 1)
        }
        .animation(calm ? Theme.ease(0.16) : .spring(duration: 0.7, bounce: 0.12), value: sun)
        .animation(calm ? Theme.ease(0.28) : .easeInOut(duration: 0.75), value: state == .on)
        .opacity(calm && state == .on ? 0 : 1)
        .allowsHitTesting(state != .on)
        .accessibilityHidden(state == .on)
        .task(id: state == .starting) { await climb() }
        .task(id: state == .shuttingDown) {
            stuck = false
            guard state == .shuttingDown, (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            stuck = true
        }
    }

    // MARK: The picture

    /// The sea moves while Rove works, and rests when it is your turn.
    private var scene: some View {
        TimelineView(.animation(paused: calm || !working)) { time in
            WaveScene(sun: sun, open: state == .on && !calm ? 1 : 0,
                      drift: sea + (movingSince.map { max(0, time.date.timeIntervalSince($0)) } ?? 0) * 0.5)
        }
        .onChange(of: working, initial: true) { _, working in
            if working {
                movingSince = .now
            } else if let since = movingSince {
                sea += Date.now.timeIntervalSince(since) * 0.5
                movingSince = nil
            }
        }
    }

    private var working: Bool {
        switch state {
        case .installing, .starting, .shuttingDown: true
        default: false
        }
    }

    private var sun: Double {
        switch state {
        case .notInstalled: 0.2
        case .installing(let progress): 0.2 + 0.3 * progress.fraction
        case .installFailed, .startFailed: 0.24
        case .off: held ?? 0.5
        case .starting: 0.6 + 0.35 * climbed
        case .on: 0.95
        case .shuttingDown: 0.3
        }
    }

    private func climb() async {
        climbed = 0
        guard state == .starting else { return }
        let begun = ContinuousClock.now
        while !Task.isCancelled {
            let gone = (ContinuousClock.now - begun) / .seconds(1)
            // Most of the way in the usual time, then ever slower: it never claims to have arrived.
            climbed = 1 - exp(-2 * gone / model.expectedStart)
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func pull(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { drag in
                let moved = -drag.translation.height / WaveScene.travel(in: size)
                // With the finger up to the top; past either end it gives less and less.
                let wanted = 0.5 + moved
                var now = Transaction()
                now.disablesAnimations = true
                withTransaction(now) {
                    held = wanted > 1 ? 1 + (wanted - 1) * 0.3 : wanted < 0.5 ? 0.5 + (wanted - 0.5) * 0.3 : wanted
                }
            }
            .onEnded { drag in
                let landing = 0.5 - drag.predictedEndTranslation.height / WaveScene.travel(in: size)
                held = nil
                if landing > 0.8 { model.start() }
            }
    }

    // MARK: The words

    private var bar: some View {
        HStack(spacing: 10) {
            RoveMark().frame(height: 26)
            Text("Rove").font(Theme.font(26, 700)).tracking(-0.9)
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
                .font(Theme.font(width == .compact ? 44 : 68, 700, relativeTo: .largeTitle))
                .tracking(width == .compact ? -1.5 : -2.4)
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
        case .off: "Pull up the sun, or tap Start."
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
