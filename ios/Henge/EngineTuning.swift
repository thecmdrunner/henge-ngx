import Foundation

/// Engine settings, without a rebuild. Defaults below, then the Performance settings,
/// then Documents/henge-env.txt (KEY=VALUE per line, # comments; {Documents} in a value is that folder) overrides them all.
/// Applied at launch and again before Linux starts, so changes need no relaunch.
enum EngineTuning {
    static let superblocksKey = "henge.perf.superblocks"
    static let wfiSpinKey = "henge.perf.wfiSpin"
    static let fastFlushKey = "henge.perf.fastFlush"
    static let hotLoopsKey = "henge.perf.hotLoops"
    static let defaultHotLoops = true
    static let groupsKey = "henge.perf.groups"

    static let defaults: [String: String] = [
        "HV_WFI_SPIN": "0",    // microseconds an idle CPU watches for work before sleeping
        "HV_FLUSH": "2",       // disk flush: F_BARRIERFSYNC, ordered but without a full fsync
        // Disk writes go straight to storage, not through iPadOS's file cache (host/disk.c): a cached write needs a fresh
        // page of the iPad's memory for every 16 KB, and iPadOS closes the app when it runs out. 1 = cached.
        "HV_WRITE_CACHE": "0",
        // The shared folder skips iPadOS's file cache too (devices/virtio_fs.c). 1 = cached.
        "HV_FS_CACHE": "0",
        // An iPad measured 11% more frames with grouped accesses (one TLB check for several on one register, issue #164).
        "HV_GROUPS": "1",
        // Share page checks for bounded color table reads (docs/jit-gather.md).
        "HV_JIT_GATHER": "1",
        // Keep a load result for the next instruction in loops such as deflate (docs/streaming-compression.md).
        "HV_LOAD_FORWARD": "1",
        // Image loops measured on the M5 iPad (docs/image-paths.md). Each can be disabled in henge-env.txt.
        "HV_INDEXED_STREAMS": "1", // indexed SIMD loops used by vImage channel shuffles
        "HV_JIT_REFILL": "1",      // grouped byte reads used by the JPEG decoder
        "HV_STATS": "0",       // seconds between engine stats lines in the log; 0 = off, 10 in developer mode
        "HV_STATS_HASH": "0",  // 1 also walks the full translated-block table on the guest CPU thread
        // While scrolling: frames shown more than 25 ms apart, and what Henge did in that gap (core/scroll_trace.c). On by
        // default to find the stutters users still see (2026-12-10); a few lines per scroll, no cost while not scrolling.
        "HV_SCROLL_TRACE": "1",
    ]

    static func apply(preferences d: UserDefaults = .standard,
                      documents docs: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]) {
        var env = defaults
        // Superblocks default ON (ship posture): only an explicit stored off turns it off.
        if d.object(forKey: superblocksKey) == nil || d.bool(forKey: superblocksKey) { env["HV_SUPERBLOCKS"] = "1" } else { unsetenv("HV_SUPERBLOCKS") }
        if d.object(forKey: groupsKey) as? Bool == false { env["HV_GROUPS"] = "0" }
        let hotLoops = d.object(forKey: hotLoopsKey) as? Bool ?? defaultHotLoops
        env["HV_HOT_LOOPS"] = hotLoops ? "1" : "0"
        if d.bool(forKey: wfiSpinKey) { env["HV_WFI_SPIN"] = "50" }
        if d.object(forKey: fastFlushKey) as? Bool == false { env["HV_FLUSH"] = "0" }
        if d.bool(forKey: LinuxModel.developerKey) { env["HV_STATS"] = "10" }
        // GPU command trace: on while Documents/trace-on exists (it is checked every frame, so it can be toggled live).
        env["HV_PVG_TRACE_FILE"] = docs.appendingPathComponent("trace-on").path
        // Only an explicit clip path in henge-env.txt runs the lab benchmark. Clear any previous session's path.
        unsetenv("HV_VT_BENCH")
        let url = docs.appendingPathComponent("henge-env.txt")
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
                // {Documents} stands for this folder: its absolute path changes when Henge is reinstalled.
                env[String(line[..<eq]).trimmingCharacters(in: .whitespaces)] = String(line[line.index(after: eq)...])
                    .trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "{Documents}", with: docs.path)
            }
        }
        for (k, v) in env.sorted(by: { $0.key < $1.key }) {
            setenv(k, v, 1)
            HengeLog.log("tuning", "\(k)=\(v)")
        }
    }
}
