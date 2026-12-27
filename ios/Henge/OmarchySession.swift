import Foundation
import UIKit

extension OmarchyInstaller {
    static let bundled = available(in: Bundle.main.bundleURL, support: .applicationSupportDirectory)

    /// In Files under Rove, and in Linux as ~/Shared.
    static let sharedFolder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Shared", isDirectory: true)

    func prepare(resources: OmarchyResources) throws -> UInt64 {
        guard installed else { throw Failure("Install Linux first.") }
        try validateDisk()
        try FileManager.default.createDirectory(at: Self.sharedFolder, withIntermediateDirectories: true)
        var ticket: UInt64 = 0
        var error = [CChar](repeating: 0, count: 512)
        let sound = UserDefaults.standard.object(forKey: OmarchyResources.soundKey) as? Bool ?? true
        let boot = bootFiles(in: assets.appendingPathComponent("display"))
        let result = henge_vm_prepare_arch(kernel.path, boot.tree.path, boot.initrd?.path, disk.path,
                                           Self.sharedFolder.path, resources.ramMB, Int32(resources.cpus),
                                           sound ? 1 : 0, &ticket, &error, error.count)
        guard result == 0 else { throw Failure(String(cString: error)) }
        return ticket
    }
}

@MainActor @Observable
final class OmarchySession {
    enum Phase: Equatable {
        case preparing, installing(OmarchyInstaller.Progress), starting, running, paused, stopping, failed(String)
    }

    let installer: OmarchyInstaller

    init(installer: OmarchyInstaller) { self.installer = installer }

    private(set) var phase: Phase = .preparing
    private(set) var resumeFailed = false
    private(set) var cancelling = false
    private var active = true
    private var shutdownRequested = false
    private var installation: Task<Void, Error>?
    private var monitorSleep: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func cancel() {
        cancelling = true
        installation?.cancel()
    }

    func sceneChanged(active: Bool) {
        self.active = active
        monitorSleep?.cancel()
        if active {
            HardwareMouse.shared.refresh()
        } else {
            HardwareMouse.shared.focusArch(active: false, capture: false)
            HardwareKeys.releaseAll()
            StickyKeys.shared.releaseAll()
            HardwareMouse.shared.releaseButtons()
            if phase == .running || phase == .stopping {
                if backgroundTask == .invalid {
                    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pause Linux") { [weak self] in
                        Task { @MainActor in self?.endBackgroundTask() }
                    }
                }
            }
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    func shutDown() {
        guard phase == .running || phase == .stopping else { return }
        shutdownRequested = true
        phase = .stopping
        monitorSleep?.cancel()
        let generation = henge_vm_generation()
        Task.detached {
            if henge_vm_generation() == generation { henge_vm_power_button() }
        }
    }

    func forceStop() {
        guard phase == .running || phase == .paused || phase == .stopping else { return }
        phase = .stopping
        monitorSleep?.cancel()
        henge_vm_stop()
    }

    func retryResume() {
        resumeFailed = false
        monitorSleep?.cancel()
    }

    private func install(_ source: OmarchyInstaller.Source) async throws {
        let idle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            installation = nil
            UIApplication.shared.isIdleTimerDisabled = idle
        }
        phase = .installing(.preparing)
        let work = Task.detached(priority: .userInitiated) { [weak self, installer] in
            try await installer.install(from: source) { [weak self] update in
                Task { @MainActor in
                    guard let self, !self.cancelling, case .installing = self.phase else { return }
                    self.phase = .installing(update)
                }
            }
        }
        installation = work
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func run(source: OmarchyInstaller.Source?, close: @MainActor () -> Void) async {
        defer { endBackgroundTask() }
        do {
            if let source {
                try await install(source)
                close()
                return
            }
            guard JITBootstrap.ready, henge_vm_can_start() != 0 else {
                throw OmarchyInstaller.Failure("Close Rove in the app switcher, open it again and start Linux.")
            }
            // A guest reboot keeps the configuration chosen at Start.
            let resources = OmarchyResources.load()
            repeat {
                if cancelling || Task.isCancelled { throw CancellationError() }
                try await start(resources: resources)
                await monitor()
                if Task.isCancelled { return }
            } while henge_vm_exit_outcome() == Int32(HENGE_VM_OUTCOME_RESTART.rawValue)
            let outcome = henge_vm_exit_outcome()
            if outcome == Int32(HENGE_VM_OUTCOME_SHUTDOWN.rawValue) || outcome == Int32(HENGE_VM_OUTCOME_HOST_STOP.rawValue) {
                close()
            } else {
                throw OmarchyInstaller.Failure("Linux stopped by itself (\(String(cString: henge_vm_exit_reason()))).")
            }
        } catch is CancellationError {
            close()
        } catch {
            if cancelling || Task.isCancelled { close() }
            else { phase = .failed(error.localizedDescription) }
        }
    }

    private func start(resources: OmarchyResources) async throws {
        phase = .starting
        shutdownRequested = false
        guard GuestMemory.prepare(directory: installer.directory, requestedMB: resources.ramMB) >= resources.ramMB else {
            let advice = resources.memoryGB > OmarchyResources.memoryChoices.lowerBound
                ? "Choose less memory in Settings, or free up storage."
                : "Free up storage, then try again."
            throw OmarchyInstaller.Failure("There isn’t room for Linux’s \(resources.memoryGB) GB of memory. \(advice)")
        }
        JITBootstrap.releaseLingeringDebugger()
        let ticket = try await Task.detached(priority: .userInitiated) { [installer] in
            try installer.prepare(resources: resources)
        }.value
        while !active && !cancelling && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !cancelling && !Task.isCancelled else {
            _ = henge_vm_finish_start(ticket, 0, nil, 0)
            throw CancellationError()
        }
        var error = [CChar](repeating: 0, count: 512)
        guard henge_vm_finish_start(ticket, 1, &error, error.count) == 0 else {
            throw OmarchyInstaller.Failure(String(cString: error))
        }
        phase = .running
        OmarchyClipboardSync.guestCopies = henge_vm_arch_copies
        HardwareMouse.shared.start()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    /// Pause CPUs and drain storage while offscreen. RAM stays in this
    /// process only.
    private func monitor() async {
        let generation = henge_vm_generation()
        var nextSample = ContinuousClock.now.advanced(by: .seconds(30))
        var thermal = ProcessInfo.processInfo.thermalState
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        var host = OmarchyHostStatus()
        var cable = OmarchyCable()
        var saving: Bool?
        HengeLog.logFootprint("omarchy-start")
        defer {
            monitorSleep = nil
            device.isBatteryMonitoringEnabled = wasMonitoring
            HardwareKeys.releaseAll()
            StickyKeys.shared.releaseAll()
            HardwareMouse.shared.stop()
            UIApplication.shared.isIdleTimerDisabled = false
            endBackgroundTask()
        }
        while henge_vm_generation() == generation && henge_vm_state() != 2 {
            if Task.isCancelled {
                henge_vm_stop()
                return
            }
            if !active && henge_vm_state() == 1 {
                let paused = await Task.detached(priority: .userInitiated) {
                    var error = [CChar](repeating: 0, count: 256)
                    return henge_vm_pause(&error, error.count) == 0
                }.value
                if paused { phase = .paused }
            } else if active && henge_vm_state() == 4 && !resumeFailed {
                let resumed = await Task.detached(priority: .userInitiated) { henge_vm_continue() == 0 }.value
                if resumed {
                    phase = shutdownRequested ? .stopping : .running
                    HardwareMouse.shared.refresh()
                } else {
                    resumeFailed = true
                }
            }
            if active || henge_vm_state() == 4 { endBackgroundTask() }
            if active && phase == .running {
                host.update(device)
                cable.update()
                if saving != OmarchyResources.savesBattery() {
                    saving = OmarchyResources.savesBattery()
                    henge_vm_arch_save_battery(saving == true ? 1 : 0)
                }
            } else {
                host = OmarchyHostStatus()
            }
            if active && ContinuousClock.now >= nextSample {
                nextSample = .now.advanced(by: .seconds(30))
                HengeLog.logFootprint("omarchy")
                let state = ProcessInfo.processInfo.thermalState
                if thermal != state {
                    HengeLog.log("omarchy", "Thermal state changed from \(thermal.rawValue) to \(state.rawValue)")
                    thermal = state
                }
            }
            // Scene changes wake this immediately, even during a long
            // idle period. Recheck if the scene changed during pause/resume.
            if active && henge_vm_state() == 4 && !resumeFailed { continue }
            let delay: Duration = phase == .stopping || (!active && phase != .paused) ? .milliseconds(100) : .seconds(1)
            let wait = Task<Void, Never> { try? await Task.sleep(for: delay, tolerance: delay / 4) }
            monitorSleep = wait
            await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
        }
    }
}

/// Without a network on the iPad, programs in Linux see a working cable and nobody at the other end, so they try again
/// every few seconds. After half a minute take the cable out, so they wait. It goes back in as soon as there is a network.
private struct OmarchyCable {
    private var lost: ContinuousClock.Instant?
    private var pluggedIn = true

    @MainActor mutating func update() {
        lost = JITCoordinator.shared.networkSituation == .offline ? lost ?? .now : nil
        let plug = lost.map { $0.duration(to: .now) < .seconds(30) } ?? true
        guard plug != pluggedIn else { return }
        pluggedIn = plug
        henge_vm_arch_network(plug ? 1 : 0)
        HengeLog.log("omarchy", plug ? "The network is back" : "No network, so Linux's cable is out")
    }
}

/// Reuse the session monitor's wakeups. A fresh sample after resume keeps
/// time spent suspended out of the CPU readout in the Wayland panel.
private struct OmarchyHostStatus {
    private var wall: UInt64 = 0
    private var cpu: UInt64 = 0

    @MainActor mutating func update(_ device: UIDevice) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard wall == 0 || now - wall >= 2_000_000_000 else { return }
        let used = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let percent = wall == 0 ? 0 : (100 * Double(used &- cpu) / Double(now - wall)).rounded()
        let plugged = device.batteryState == .charging || device.batteryState == .full
        // The app's own window is always dark. The screen keeps the iPad's setting.
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let dark: Int32 = switch scene?.screen.traitCollection.userInterfaceStyle {
        case .dark: 1
        case .light: 0
        default: -1
        }
        let level = device.batteryLevel
        let charge = level >= 0 ? Int32((100 * level).rounded()) : -1
        henge_vm_arch_status(wall == 0 ? TimeZone.current.identifier : nil, charge, plugged ? 1 : 0,
                             Int32(ProcessInfo.processInfo.thermalState.rawValue) + 1, Int32(min(percent, 65_535)), dark)
        wall = now
        cpu = used
    }
}
