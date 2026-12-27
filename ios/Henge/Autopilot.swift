import Foundation
import SwiftUI
import UIKit

/// Testing a build on a device nobody is holding. Rove follows Documents/henge-autopilot.txt when it is
/// launched with HENGE_AUTOPILOT set, as in
///   xcrun devicectl device process launch -e '{"HENGE_AUTOPILOT":"1"}' --device ID BUNDLE
/// or, for a launch by hand, once: at launch Documents/henge-autopilot-once.txt is renamed to
/// henge-autopilot.txt and followed, so the next launch runs nothing. Put the files there with
/// devicectl device copy to. One command per line, picking up lines added later while it runs:
///   omarchy            install Linux from Documents/Henge-Omarchy-ARM.zip if needed, then start it once JIT is on
///   omarchy-set MEM CPUS   memory (GB) and CPUs for the next start
///   omarchy-backup     copy Linux, shut down, into Documents/Backup without the disk's empty space
///   omarchy-restore    install Linux from Documents/Backup, unless it is installed already
///   start              tap Start
///   show STATE         draw the start screen in a state without being in it: get, half, installing, broken, off,
///                      starting, stopping, failed, or real for what is true
///   settings, approve, close   open Settings or the approval, or close them
///   shutdown, stop     ask Linux to shut down, or turn it off
///   unattended         no shared clipboard, whose question would stop the app, and Linux goes on under other system alerts
///   wait SECONDS
///   type TEXT          typed into Linux (the log shows only how long it is)
///   key CODE           a Linux key code (28 is Return, 1 is Escape)
///   chord CODE CODE…   Linux key codes held together (125 is Super, 42 Shift, 57 Space, 28 Return)
///   at X Y             the pointer to a fraction of the screen (0 to 1); tap: a click where it is
///   touch X Y          a finger's tap on the touchscreen, as a fraction of the screen (0 to 1)
///   swipe X1 Y1 X2 Y2 MS [FINGERS]   fingers (1 to 10, side by side) sliding that far in MS milliseconds
///   pinch X Y FROM TO MS   two fingers around X Y, their distance going from FROM to TO (fractions of the width)
///   move X1 Y1 X2 Y2 MS [BUTTON]   the pointer there and back twice, 120 reports a second, holding a button (0 is left)
///   wheel N MS         N wheel steps, 30 times a second
///   scroll N MS        N pixels a second, 120 times a second
///   frames [NAME]      start timing Linux's frames, or stop and write them to Documents/NAME as CSV
///   env NAME [VALUE]   set (or unset) an engine environment setting for the next start
///   battery 0|1        the Optimize battery switch, which stays as it was left
///   log TEXT           a marker in henge.log
///   exit               quit Rove
/// Each command is written to henge.log as it runs, so the log has the timeline.
enum Autopilot {
    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    /// Set by the unattended command, before Linux starts.
    @MainActor private(set) static var unattended = false

    /// Launched from a Mac, which attaches the debugger itself.
    static let launchedByMac = ProcessInfo.processInfo.environment["HENGE_AUTOPILOT"] != nil

    /// Launched for testing: by environment, or by a one-time file (used up here).
    static let enabled: Bool = {
        if launchedByMac { return true }
        let once = docs.appendingPathComponent("henge-autopilot-once.txt"), plan = docs.appendingPathComponent("henge-autopilot.txt")
        guard FileManager.default.fileExists(atPath: once.path) else { return false }
        try? FileManager.default.removeItem(at: plan)
        return (try? FileManager.default.moveItem(at: once, to: plan)) != nil
    }()

    @MainActor static func run(model: LinuxModel, settings: Binding<Bool>) async {
        guard enabled else { return }
        let url = docs.appendingPathComponent("henge-autopilot.txt")
        HengeLog.log("autopilot", "following \(url.lastPathComponent)")
        var done = 0 // lines already run
        while !Task.isCancelled {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            var lines = text.components(separatedBy: "\n")
            lines.removeLast() // only whole lines: the last piece has no newline yet
            if lines.count < done { done = 0 } // a new file
            while done < lines.count, !Task.isCancelled {
                let line = lines[done].trimmingCharacters(in: .whitespaces)
                done += 1
                if line.isEmpty || line.hasPrefix("#") { continue }
                /* What is typed may be a password: the log gets its length only. */
                HengeLog.log("autopilot", line.hasPrefix("type ") ? "type (\(line.count - 5) characters)" : line)
                if line == "omarchy" { await startLinux(model) }
                else { await perform(line, model: model, settings: settings) }
            }
            // Nobody may be there to unlock the device between one Linux and the next.
            if !UIApplication.shared.isIdleTimerDisabled { UIApplication.shared.isIdleTimerDisabled = true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    @MainActor private static func startLinux(_ model: LinuxModel) async {
        guard let installer = model.installer else { HengeLog.log("autopilot", "this build has no Linux"); return }
        if !installer.installed {
            model.install(from: .file(docs.appendingPathComponent("Henge-Omarchy-ARM.zip")))
            for _ in 0..<1200 where !installer.installed { try? await Task.sleep(nanoseconds: 500_000_000) }
            guard installer.installed else { HengeLog.log("autopilot", "Linux did not install"); return }
            HengeLog.log("autopilot", "Linux installed")
            try? await Task.sleep(nanoseconds: 2_000_000_000) // its installation closes first
        }
        for _ in 0..<240 where !JITBootstrap.ready { try? await Task.sleep(nanoseconds: 500_000_000) }
        guard JITBootstrap.ready else { HengeLog.log("autopilot", "JIT is not on; not starting Linux"); return }
        model.start()
    }

    @MainActor private static func state(_ name: String) -> LinuxModel.State? {
        switch name {
        case "get": .notInstalled(received: 0)
        case "half": .notInstalled(received: 512_000_000)
        case "installing": .installing(.downloading(812_000_000, 1_203_851_114))
        case "broken": .installFailed("Free up storage first. Rove needs 10.74 GB for Linux.")
        case "off": .off
        case "starting": .starting
        case "stopping": .shuttingDown
        case "failed": .startFailed("The iPad didn’t let Linux start. Check that Wi-Fi is on and other VPNs are off, then try again.")
        default: nil
        }
    }

    /// Fingers on the Linux touchscreen, 60 reports a second. `at` places them for each fraction of the time, 0 to 1.
    @MainActor private static func touch(milliseconds: Double, at: (Double) -> [CGPoint]) async {
        func send(_ phase: ArchTouch<Int>.Phase, _ points: [CGPoint]) {
            let report = points.enumerated().map {
                henge_touch(slot: Int32($0.offset), phase: phase.rawValue, x: $0.element.x, y: $0.element.y)
            }
            henge_vm_touchscreen(report, Int32(report.count))
        }
        send(.down, at(0))
        let steps = Int(min(max(milliseconds, 0), 60_000) / 1000 * 60) + 1
        for step in 1...steps {
            try? await Task.sleep(nanoseconds: 16_666_667)
            send(.move, at(Double(step) / Double(steps)))
        }
        send(.up, at(1))
    }

    /// Runs `step` with each fraction of the time, 0 to 1, off the main thread and on an even clock.
    private static func pace(milliseconds: Double, rate: Double, step: @escaping @Sendable (Double) -> Void) async {
        await Task.detached(priority: .userInitiated) {
            let steps = max(1, Int(min(max(milliseconds, 0), 60_000) / 1000 * rate)), start = ContinuousClock.now
            for i in 1...steps {
                try? await Task.sleep(until: start + .seconds(Double(i) / rate), tolerance: .zero)
                step(Double(i) / Double(steps))
            }
        }.value
    }

    @MainActor private static func perform(_ line: String, model: LinuxModel, settings: Binding<Bool>) async {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "show": model.pretend(state(arg))
        case "settings": settings.wrappedValue = true
        case "approve": model.approving = true
        case "close":
            settings.wrappedValue = false
            model.approving = false
        case "start": model.start() // as the Start button does, with the app's own approval
        case "shutdown": model.shutDown()
        case "omarchy-set":
            let v = arg.split(separator: " ").compactMap { Int($0) }
            guard v.count == 2 else { HengeLog.log("autopilot", "omarchy-set wants MEM CPUS"); return }
            UserDefaults.standard.set(v[0], forKey: OmarchyResources.memoryKey)
            UserDefaults.standard.set(v[1], forKey: OmarchyResources.cpuKey)
        case "omarchy-backup", "omarchy-restore":
            guard let installer = model.installer else { HengeLog.log("autopilot", "this build has no Linux"); return }
            let backup = docs.appendingPathComponent("Backup", isDirectory: true), restoring = parts[0] == "omarchy-restore"
            let result = await Task.detached(priority: .userInitiated) {
                Result { try restoring ? installer.restore(from: backup) : installer.backUp(to: backup) }
            }.value
            switch result {
            case .success: HengeLog.log("autopilot", "\(parts[0]) done")
            case .failure(let error): HengeLog.log("autopilot", "\(parts[0]) failed: \(error.localizedDescription)")
            }
        case "chord":
            let codes = arg.split(separator: " ").compactMap { UInt16($0) }
            for code in codes { henge_vm_key(code, 1); try? await Task.sleep(nanoseconds: 40_000_000) }
            for code in codes.reversed() { henge_vm_key(code, 0) }
        case "at":
            let xy = arg.split(separator: " ").compactMap { Double($0) }
            if xy.count == 2 { henge_vm_pointer_at(xy[0], xy[1]) }
        case "tap":
            henge_vm_mouse_button(0, 1)
            try? await Task.sleep(nanoseconds: 80_000_000)
            henge_vm_mouse_button(0, 0)
        case "touch":
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2 else { HengeLog.log("autopilot", "touch wants X Y"); return }
            await touch(milliseconds: 80) { _ in [CGPoint(x: v[0], y: v[1])] }
        case "swipe":
            let v = arg.split(separator: " ").compactMap { Double($0) }
            let fingers = v.count == 6 ? v[5] : 1
            guard v.count == 5 || v.count == 6, (1...10).contains(fingers) else {
                HengeLog.log("autopilot", "swipe wants X1 Y1 X2 Y2 MS [FINGERS]")
                return
            }
            await touch(milliseconds: v[4]) { t in
                (0..<Int(fingers)).map { i in
                    CGPoint(x: v[0] + (v[2] - v[0]) * t + (Double(i) - (Double(Int(fingers)) - 1) / 2) * 0.06,
                            y: v[1] + (v[3] - v[1]) * t)
                }
            }
        case "pinch":
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 5 else { HengeLog.log("autopilot", "pinch wants X Y FROM TO MS"); return }
            await touch(milliseconds: v[4]) { t in
                let half = (v[2] + (v[3] - v[2]) * t) / 2
                return [CGPoint(x: v[0] - half, y: v[1]), CGPoint(x: v[0] + half, y: v[1])]
            }
        case "move":
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 5 || v.count == 6 else { HengeLog.log("autopilot", "move wants X1 Y1 X2 Y2 MS [BUTTON]"); return }
            let button = v.count == 6 ? Int32(v[5]) : nil
            henge_vm_pointer_at(v[0], v[1])
            try? await Task.sleep(nanoseconds: 60_000_000)
            if let button { henge_vm_mouse_button(button, 1) }
            await pace(milliseconds: v[4], rate: 120) { t in
                let a = 0.5 - 0.5 * cos(t * 4 * .pi)
                henge_vm_pointer_at(v[0] + (v[2] - v[0]) * a, v[1] + (v[3] - v[1]) * a)
            }
            if let button { henge_vm_mouse_button(button, 0) }
        case "wheel":
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2 else { HengeLog.log("autopilot", "wheel wants N MS"); return }
            await pace(milliseconds: v[1], rate: 30) { _ in henge_vm_mouse_scroll(0, Int32(v[0])) }
        case "scroll": // PIXELS-A-SECOND MS, in the steps a hand on a trackpad makes
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2 else { HengeLog.log("autopilot", "scroll wants PIXELS MS"); return }
            await pace(milliseconds: v[1], rate: 120) { _ in henge_vm_scroll_by(0, v[0] / 120) }
            henge_vm_scroll_stop()
        case "frames":
            henge_vm_arch_frames(arg.isEmpty ? nil : docs.appendingPathComponent(arg).path)
            HengeLog.log("autopilot", HengeLog.processPowerCounters())
        case "battery": // "battery 1": the Optimize battery switch
            UserDefaults.standard.set(arg == "1", forKey: OmarchyResources.batteryKey)
        case "unattended":
            unattended = true
        case "wait":
            try? await Task.sleep(nanoseconds: UInt64((Double(arg) ?? 0) * 1e9))
        case "type":
            await Keys.typeSlowly(arg)
        case "key":
            if let code = UInt16(arg) { Keys.press(code) }
        case "env": // "env HV_QOS ui": an engine setting (one not in henge-env.txt, which wins)
            let kv = arg.split(separator: " ", maxSplits: 1).map(String.init)
            if kv.count == 2 {
                setenv(kv[0], kv[1], 1)
                HengeLog.log("autopilot", "env \(kv[0])=\(kv[1]) for the next start")
            } else if kv.count == 1 {
                unsetenv(kv[0])
                HengeLog.log("autopilot", "env \(kv[0]) unset")
            }
        case "log": // already in the log; the wall clock too, to line it up with things measured elsewhere
            HengeLog.log("autopilot", String(format: "at %.3f", Date().timeIntervalSince1970))
        case "stop":
            model.forceStop()
        case "exit":
            HengeLog.log("autopilot", "quitting")
            try? await Task.sleep(nanoseconds: 300_000_000)
            exit(0)
        default:
            HengeLog.log("autopilot", "unknown command")
        }
    }
}
