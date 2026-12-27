import Foundation

@MainActor final class World {
    var count = 1, device: String?, guest: String?, up = true, reads = 0, writes = 0, sends = 0, fetches = 0
    var during: (() -> Void)?
    func copy(_ text: String?) { device = text; count += 1 }
    var boot: UInt64 = 1
    func step() async { await sync.step(guest: boot) }
    lazy var sync = OmarchyClipboardSync(
        board: .init(changeCount: { self.count }, read: { self.reads += 1; return self.device },
                     write: { self.writes += 1; self.copy($0) }),
        exchange: { text in
            guard self.up else { return .unavailable }
            defer { self.during?(); self.during = nil }
            if let text { self.sends += 1; self.guest = text; return .done(nil) }
            self.fetches += 1
            return .done(self.guest)
        })
}

@main struct Tests {
    @MainActor static func main() async {
        var failed = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { failed += 1 } }

        var w = World()
        w.copy("from iPad"); await w.step()
        check("device text reaches Omarchy", w.guest == "from iPad")
        for _ in 0..<5 { await w.step() }
        check("settles: one read, one send, no echo", w.reads == 1 && w.sends == 1 && w.writes == 0)
        w.guest = "from Omarchy"; await w.step()
        check("Omarchy text reaches the device", w.device == "from Omarchy")
        for _ in 0..<5 { await w.step() }
        check("no echo back, and our own write is never read", w.sends == 1 && w.writes == 1 && w.reads == 1)
        w.copy("newer"); await w.step()
        check("the device wins after another app copies", w.guest == "newer")

        w = World(); w.up = false; w.copy("waiting")
        await w.step(); await w.step(); w.up = true; await w.step()
        check("resent once Omarchy answers, read once", w.guest == "waiting" && w.reads == 1)

        w = World(); w.guest = "text"; await w.step(); w.copy(nil); let writes = w.writes
        await w.step(); await w.step()
        check("an image on the device isn't overwritten", w.device == nil && w.writes == writes)

        w = World(); w.copy(String(repeating: "x", count: OmarchyClipboardSync.maxBytes + 1)); await w.step()
        check("text over 1 MiB stays put", w.sends == 0)
        w.copy("a\0b"); await w.step()
        check("text with NUL stays put", w.sends == 0)

        w = World(); await w.step(); w.guest = "old"; w.during = { w.copy("fresh") }
        await w.step()
        check("a copy during the exchange isn't lost", w.device == "fresh")
        await w.step()
        check("and is sent next", w.guest == "fresh")

        w = World(); w.copy("kept"); await w.step(); w.guest = nil; w.boot = 2; await w.step()
        check("a restarted Linux gets the text again, without another read", w.guest == "kept" && w.reads == 1)
        w.guest = "from Omarchy"; await w.step(); w.guest = nil; w.boot = 3; w.up = false
        await w.step(); w.up = true; await w.step(); await w.step()
        check("also when it came from Linux, once Linux is up", w.guest == "from Omarchy" && w.device == "from Omarchy")

        var copies: UInt32 = 1
        OmarchyClipboardSync.guestCopies = { copies }
        w = World(); w.copy(nil); w.guest = "first"
        for _ in 0..<5 { await w.step() }
        check("fetched once while Linux copies nothing", w.fetches == 1 && w.device == "first")
        w.guest = "second"; copies += 1; w.up = false; await w.step(); w.up = true
        for _ in 0..<5 { await w.step() }
        check("fetched again after a copy in Linux, also when it had no answer at first", w.fetches == 2 && w.device == "second")
        w.guest = "third"; copies += 1; w.during = { w.guest = "fourth"; copies += 1 }
        for _ in 0..<5 { await w.step() }
        check("a copy in Linux during a fetch isn't lost", w.device == "fourth")
        w.copy("from iPad"); await w.step()
        check("the device's text still goes out", w.guest == "from iPad")
        exit(failed == 0 ? 0 : 1)
    }
}
