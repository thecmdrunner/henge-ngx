import Foundation

@MainActor final class World {
    var count = 1, device: String?, guest: String?, up = true, reads = 0, writes = 0, sends = 0
    var during: (() -> Void)?
    func copy(_ text: String?) { device = text; count += 1 }
    lazy var sync = OmarchyClipboardSync(
        board: .init(changeCount: { self.count }, read: { self.reads += 1; return self.device },
                     write: { self.writes += 1; self.copy($0) }),
        exchange: { text in
            guard self.up else { return .unavailable }
            defer { self.during?(); self.during = nil }
            if let text { self.sends += 1; self.guest = text; return .done(nil) }
            return .done(self.guest)
        })
}

@main struct Tests {
    @MainActor static func main() async {
        var failed = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "ok  " : "FAIL", name); if !ok { failed += 1 } }

        var w = World()
        w.copy("from iPad"); await w.sync.step()
        check("device text reaches Omarchy", w.guest == "from iPad")
        for _ in 0..<5 { await w.sync.step() }
        check("settles: one read, one send, no echo", w.reads == 1 && w.sends == 1 && w.writes == 0)
        w.guest = "from Omarchy"; await w.sync.step()
        check("Omarchy text reaches the device", w.device == "from Omarchy")
        for _ in 0..<5 { await w.sync.step() }
        check("no echo back, and our own write is never read", w.sends == 1 && w.writes == 1 && w.reads == 1)
        w.copy("newer"); await w.sync.step()
        check("the device wins after another app copies", w.guest == "newer")

        w = World(); w.up = false; w.copy("waiting")
        await w.sync.step(); await w.sync.step(); w.up = true; await w.sync.step()
        check("resent once Omarchy answers, read once", w.guest == "waiting" && w.reads == 1)

        w = World(); w.guest = "text"; await w.sync.step(); w.copy(nil); let writes = w.writes
        await w.sync.step(); await w.sync.step()
        check("an image on the device isn't overwritten", w.device == nil && w.writes == writes)

        w = World(); w.copy(String(repeating: "x", count: OmarchyClipboardSync.maxBytes + 1)); await w.sync.step()
        check("text over 1 MiB stays put", w.sends == 0)
        w.copy("a\0b"); await w.sync.step()
        check("text with NUL stays put", w.sends == 0)

        w = World(); await w.sync.step(); w.guest = "old"; w.during = { w.copy("fresh") }
        await w.sync.step()
        check("a copy during the exchange isn't lost", w.device == "fresh")
        await w.sync.step()
        check("and is sent next", w.guest == "fresh")
        exit(failed == 0 ? 0 : 1)
    }
}
