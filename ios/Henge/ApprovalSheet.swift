import SwiftUI

/// The one-time permission, in plain words. The iPad lets an app run a whole computer only when a paired "computer" says
/// so, and Rove is its own (JIT/JITPairing.swift). Everything after the code happens by itself.
struct ApprovalSheet: View {
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @Environment(\.dismiss) private var dismiss

    private enum Step: Int { case begin, settings, code, finishing }

    private var step: Step {
        switch pairing.phase {
        case .waiting: .settings
        case .pin: .code
        case .paired: .finishing
        case .idle, .failed: .begin
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 44, height: 44)
                        .background(Theme.raised, in: Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
                .accessibilityLabel("Close")
            }
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 10) {
                        Text("Let Linux run")
                            .font(Theme.font(40, 700, relativeTo: .largeTitle)).tracking(-1.4)
                            .foregroundStyle(Theme.text)
                        Text("Your \(Device.name) asks for this once. It takes about a minute.")
                            .font(Theme.font(17, 400)).foregroundStyle(Theme.muted)
                    }
                    .multilineTextAlignment(.center)
                    VStack(spacing: 10) {
                        row(.begin, "Tap Begin", "Allow what the \(Device.name) asks. Wi-Fi has to be on.")
                        row(.settings, "Open Settings › Privacy & Security › Developer Mode",
                            "At the bottom, tap Pair with \(OnDevicePairing.hostName). Search Settings for Developer Mode if you can’t find it.")
                        row(.code, "Type in the code", "Rove shows it here and in a notification.")
                    }
                    if case .pin(let code) = pairing.phase { ticket(code) }
                    if let problem { Text(problem).font(Theme.font(16, 500)).foregroundStyle(Theme.danger).multilineTextAlignment(.center) }
                }
                .padding(.vertical, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer.padding(.top, 12)
        }
        .padding(24)
        .background(Theme.surface)
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(28)
        .interactiveDismissDisabled(step != .begin)
        .animation(Theme.ease(0.28), value: step)
        .onAppear {
            jit.refreshPairingStatus()
            pairing.reset()
            HengeLog.log("ui", "approval opened")
        }
        .onChange(of: pairing.phase) { _, phase in
            if case .paired = phase { jit.prepareBuiltIn() }
        }
        .onChange(of: jit.prepared) { _, ready in
            if ready { jit.enableBuiltIn() } // the start screen takes over once it is on
        }
        .onDisappear {
            pairing.cancel()
            jit.setupClosed()
        }
    }

    private var problem: String? {
        if case .failed(let message) = pairing.phase { return message }
        guard step == .finishing, !jit.busy, jit.error != nil else { return nil }
        return jit.advice?.message ?? "Not yet. Check that Wi-Fi is on and other VPNs are off, then try again."
    }

    @ViewBuilder private var footer: some View {
        switch step {
        case .begin:
            Button(problem == nil ? "Begin" : "Try again") { pairing.start() }.buttonStyle(PillButtonStyle())
        case .settings, .code:
            Button("Open Settings") { Self.openDeveloperMode() }.buttonStyle(PillButtonStyle())
        case .finishing:
            if problem == nil {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Approved. If the \(Device.name) asks about a VPN, tap Allow. It never leaves this \(Device.name).")
                        .font(Theme.font(16, 450)).foregroundStyle(Theme.muted)
                }
                .frame(minHeight: 64)
            } else {
                Button("Try again") { if jit.prepared { jit.enableBuiltIn() } else { jit.prepareBuiltIn() } }.buttonStyle(PillButtonStyle())
            }
        }
    }

    private func row(_ number: Step, _ title: String, _ detail: String) -> some View {
        let done = step.rawValue > number.rawValue, now = step == number
        return HStack(spacing: 16) {
            ZStack {
                Circle().fill(done ? Theme.accent : now ? Theme.text : Theme.raised)
                if done {
                    Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.base)
                } else {
                    Text("\(number.rawValue + 1)").font(Theme.font(17, 700)).foregroundStyle(now ? Theme.base : Theme.muted)
                }
            }
            .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.font(17, 650)).foregroundStyle(Theme.text)
                Text(detail).font(Theme.font(15)).foregroundStyle(Theme.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(18)
        .background(now ? Theme.raised : Color.clear, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .opacity(done || now ? 1 : 0.6)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : now ? "Now" : "")
    }

    private func ticket(_ code: String) -> some View {
        Text(code)
            .font(Theme.mono(52, 600)).tracking(8)
            .foregroundStyle(Theme.text)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .card(raised: true)
            .transition(.opacity)
            .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
    }

    /// Straight to the right page, or to Rove's own page in Settings where iPadOS doesn't allow that.
    private static func openDeveloperMode() {
        let own = URL(string: UIApplication.openSettingsURLString)!
        guard let page = URL(string: "App-prefs:Privacy&path=DEVELOPER_MODE") else { return UIApplication.shared.open(own) }
        UIApplication.shared.open(page) { opened in
            HengeLog.log("ui", "Settings › Developer Mode \(opened ? "opened" : "refused; opening Rove's page")")
            if !opened { UIApplication.shared.open(own) }
        }
    }
}
