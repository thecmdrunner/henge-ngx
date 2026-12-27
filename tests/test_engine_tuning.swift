import Foundation

// Keep this test independent of the app's log files.
enum HengeLog {
    static func log(_ section: String, _ message: String) {}
}

enum LinuxModel { static let developerKey = "rove.developerMode" }

@main
struct TestEngineTuning {
    static func main() throws {
        let suite = "Henge.EngineTuning.Tests.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        let docs = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: docs)
        }

        func check(_ expected: String, _ name: String = "HV_HOT_LOOPS") {
            EngineTuning.apply(preferences: prefs, documents: docs)
            precondition(getenv(name).map { String(cString: $0) } == expected)
        }

        let key = EngineTuning.hotLoopsKey
        let override = docs.appendingPathComponent("henge-env.txt")
        check("1")
        precondition(prefs.object(forKey: key) == nil)
        prefs.set(false, forKey: key)
        check("0")
        try "HV_HOT_LOOPS=1".write(to: override, atomically: true, encoding: .utf8)
        check("1")
        try FileManager.default.removeItem(at: override)
        check("0")
        prefs.set(true, forKey: key)
        check("1")
        try "HV_HOT_LOOPS=0".write(to: override, atomically: true, encoding: .utf8)
        check("0")
        try FileManager.default.removeItem(at: override)
        prefs.removeObject(forKey: key)
        check("1")
        check("0", "HV_STATS")
        prefs.set(true, forKey: LinuxModel.developerKey)
        check("10", "HV_STATS")
        print("Engine tuning passed")
    }
}
