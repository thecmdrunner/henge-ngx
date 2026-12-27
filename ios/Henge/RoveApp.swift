import SwiftUI
import AVFAudio

@main
struct RoveApp: App {
    init() {
        // Order matters: HengeLog takes over stderr, so the engine's and the JIT
        // allocator's first lines land in Documents/henge.log too.
        HengeLog.start()
        HengeLog.log("boot", "address space: \(henge_largest_reservation_gb()) GB can be reserved in one piece")
        EngineTuning.apply()
        HengeLog.logFootprint("app-launch")
        JITBootstrap.noteLaunchState()
        HengeLog.log("app", "increased memory limit: \(Entitlements.increasedMemory ? "yes" : "no"); extended addressing: \(Entitlements.extendedAddressing ? "yes" : "no"); limit \(Entitlements.memoryLimitAtLaunch >> 20) MB")
        // Without the guard, a brk no debugger answers kills the app instead of failing.
        JITBootstrap.installTrapGuard()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    }

    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    @ObservedObject private var jit = JITCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = LinuxModel()
    @State private var settings = false

    /// An unattended test goes on under a system alert, which leaves the app on screen but inactive.
    private var active: Bool { scenePhase == .active || (scenePhase == .inactive && Autopilot.unattended) }

    var body: some View {
        ZStack {
            if let session = model.session, session.onScreen {
                OmarchyConsole(session: session, active: active, covered: model.state != .on || settings,
                               desktopAppeared: model.desktopAppeared, openSettings: { settings = true })
                    .background(Color.black.ignoresSafeArea())
            }
            StartScreen(model: model) { settings = true }
        }
        .background(Theme.base.ignoresSafeArea())
        .background(DarkWindow())
        .statusBarHidden(Device.isPad && model.state == .on)
        .persistentSystemOverlays(model.state == .on ? .hidden : .automatic)
        .sheet(isPresented: $model.approving) { ApprovalSheet() }
        .sheet(isPresented: $settings) { SettingsView(model: model) }
        .onOpenURL { url in
            // Shortcuts may append private output to the URL. Never log the query.
            if url.host == "tailscale" { jit.returnedFromShortcut(url) }
        }
        .alert("Couldn’t reconnect Tailscale", isPresented: $jit.showTailscaleError) {
            Button("OK") {}
        } message: {
            Text("Linux can start. Reconnect Tailscale yourself, and check that your “\(TailscaleRestore.shortcutName)” shortcut uses Tailscale’s Connect action.")
        }
        .onChange(of: active) { model.session?.sceneChanged(active: active) }
        .onChange(of: model.session?.phase) { _, phase in model.phaseChanged(phase) }
        .onChange(of: jit.attachGeneration) { model.turnedOn() } // the helper attached
        .onChange(of: jit.error) { _, error in if let error { model.turnOnFailed(error) } }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            model.appeared()
            // A debugger can open the app before it attaches. A task also runs
            // on the first appearance, when there may be no phase change.
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                if JITBootstrap.prewarmed || JITBootstrap.isLive { return }
                if JITBootstrap.debuggedFlag || JITBootstrap.canGrantOwnJIT {
                    JITBootstrap.prewarm()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return } // going into the background cancels this wait
            }
        }
        .task { await Autopilot.run(model: model, settings: $settings) } // testing only
    }
}

extension OmarchySession {
    /// Linux has a screen to show, or to keep while it is paused.
    var onScreen: Bool {
        switch phase {
        case .running, .paused, .stopping: true
        default: false
        }
    }
}
