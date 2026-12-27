import Foundation

/// How much RAM Linux gets. The engine first asks the kernel to leave it out of the app's footprint,
/// which is allowed once a debugger has attached (how JIT is turned on). If that is refused it uses
/// a file beside the disk: iOS's memory limit does not count a mapped file's pages either.
enum GuestMemory {
    /// Points the engine at the file (it is unlinked as soon as it is open) and returns the size that fits.
    static func prepare(directory: URL, requestedMB: UInt64) -> UInt64 {
        let file = directory.appendingPathComponent("ram.tmp")
        setenv("HV_RAM_FILE", file.path, 1)
        let free = (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let room = free > 0 ? UInt64(max(free - (2 << 30), 0)) >> 20 : UInt64.max
        // The address space held since JIT came on would otherwise leave only ~2.5 GB in one piece.
        henge_ios_release_high_hold()
        let reach = henge_largest_mapping_mb()
        let ram = min(requestedMB, room, reach > 512 ? reach - 512 : 0) / 512 * 512
        HengeLog.log("session", "guest RAM \(ram) MB (asked \(requestedMB), disk room \(room), largest mapping \(reach))")
        return ram
    }
}
