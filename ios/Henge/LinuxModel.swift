import SwiftUI

/// The one Linux on this iPad and what it is doing. Every screen reads `state`; only this class changes it.
@MainActor @Observable
final class LinuxModel {
    enum State: Equatable {
        /// Bytes of an unfinished download, which carries on where it stopped.
        case notInstalled(received: Int64)
        case installing(OmarchyInstaller.Progress)
        case installFailed(String)
        case off
        case starting
        case on
        case shuttingDown
        case startFailed(String)
    }

    /// Off by default: shows how things work underneath, for finding out why they don't.
    static let developerKey = "rove.developerMode"
    /// How long the last start took, so the sun can keep pace with the next one.
    private static let startSecondsKey = "rove.startSeconds"

    let installer = OmarchyInstaller.bundled
    private(set) var session: OmarchySession?
    /// The iPad has to approve Rove, once, before Linux can start.
    var approving = false
    /// The last failure is one that a new approval fixes.
    private(set) var approvalExpired = false

    private var installing = false
    private var turningOn = false
    private var failure: String?
    private var desktopShown = false
    private var received: Int64
    private var startedAt = ContinuousClock.now
    /// Testing only: shows a state without being in it.
    private var pretended: State?
    private let jit = JITCoordinator.shared

    init() { received = installer?.received ?? 0 }

    var downloadBytes: Int64 { installer?.manifest.bytes ?? 0 }
    var expectedStart: Double {
        let last = UserDefaults.standard.double(forKey: Self.startSecondsKey)
        return (3...180).contains(last) ? last : 30
    }

    var state: State {
        if let pretended { return pretended }
        if let session {
            switch session.phase {
            case .preparing: return installing ? .installing(.preparing) : .starting
            case .installing(let progress): return .installing(progress)
            case .starting: return .starting
            case .running, .paused: return desktopShown ? .on : .starting
            case .stopping: return .shuttingDown
            case .failed(let reason): return installing ? .installFailed(reason) : .startFailed(reason)
            }
        }
        if turningOn { return .starting }
        if let failure { return .startFailed(failure) }
        guard let installer else { return .installFailed("This copy of Rove was built without Linux.") }
        return installer.installed ? .off : .notInstalled(received: received)
    }

    // MARK: What people can do

    func install(from source: OmarchyInstaller.Source = .download) {
        guard let installer, !installer.installed, idle else { return }
        installing = true
        run(OmarchySession(installer: installer), source: source)
    }

    func cancelInstall() { session?.cancel() }

    func start() {
        guard installer?.installed == true, idle, !turningOn else { return }
        session = nil
        failure = nil
        approvalExpired = false
        startedAt = .now
        if JITBootstrap.ready { return boot() }
        jit.refreshPairingStatus()
        if jit.resolvedMethod == .builtIn, !jit.hasPairing {
            approving = true
            return
        }
        turningOn = true
        jit.enable()
        // Refused on the spot: nothing will report back later.
        if !jit.busy, let error = jit.error { turnOnFailed(error) }
    }

    func approveAgain() {
        session = nil
        failure = nil
        approving = true
    }

    func shutDown() { session?.shutDown() }
    func forceStop() { session?.forceStop() }

    // MARK: What happens meanwhile

    /// Rove opened, or came back to the front.
    func appeared() {
        jit.enableAtLaunchIfAsked()
        guard idle, !turningOn, installer?.installed == true, jit.busy, jit.enabledAtLaunch else { return }
        startedAt = .now
        turningOn = true
    }

    /// The approval sheet got permission, or the iPad gave it for this start.
    func turnedOn() {
        guard JITBootstrap.prewarm() else {
            if turningOn { turnOnFailed(JITBootstrap.lastFailure ?? "Close Rove in the app switcher, then open it again.") }
            return
        }
        guard turningOn || approving else { return }
        turningOn = false
        approving = false
        boot()
    }

    func turnOnFailed(_ reason: String) {
        guard turningOn else { return }
        turningOn = false
        approvalExpired = jit.advice?.actions.contains(.pairAgain) == true
        let developer = UserDefaults.standard.bool(forKey: Self.developerKey)
        failure = developer ? reason
            : approvalExpired ? "The iPad no longer recognises Rove. Approve it once more to carry on."
            : jit.networkSituation == .offline ? "Turn on Wi-Fi, then try again."
            : "The iPad didn’t let Linux start. Check that Wi-Fi is on and other VPNs are off, then try again."
    }

    func phaseChanged(_ phase: OmarchySession.Phase?) {
        if phase == .starting { // the first start, or a restart from inside Linux
            desktopShown = false
            startedAt = .now
        }
    }

    func desktopAppeared() {
        guard !desktopShown, let session, session.phase == .running else { return }
        desktopShown = true
        let elapsed = ContinuousClock.now - startedAt
        UserDefaults.standard.set(Double(elapsed.components.seconds), forKey: Self.startSecondsKey)
        HengeLog.log("app", "desktop shown after \(elapsed.components.seconds) s")
    }

    // MARK: Pieces

    /// Nothing is running, or what ran has failed.
    private var idle: Bool {
        guard let session else { return true }
        if case .failed = session.phase { return true }
        return false
    }

    private func boot() {
        guard let installer else { return }
        EngineTuning.apply()
        installing = false
        run(OmarchySession(installer: installer), source: nil)
    }

    private func run(_ next: OmarchySession, source: OmarchyInstaller.Source?) {
        failure = nil
        desktopShown = false
        session = next
        next.sceneChanged(active: UIApplication.shared.applicationState == .active)
        Task {
            await next.run(source: source) {
                if session === next { session = nil }
            }
            received = installer?.received ?? 0
        }
    }

    func pretend(_ state: State?) { pretended = state }
}
