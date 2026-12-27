import Foundation

@main
struct LoopbackPacketTests {
    /// The Internet checksum over `bytes`, as one's complement sum of 16-bit words.
    static func sum(_ bytes: [UInt8]) -> UInt16 {
        var total: UInt32 = 0
        for i in stride(from: 0, to: bytes.count, by: 2) {
            total += UInt32(bytes[i]) << 8 | (i + 1 < bytes.count ? UInt32(bytes[i + 1]) : 0)
        }
        while total >> 16 != 0 { total = total & 0xffff + total >> 16 }
        return UInt16(total)
    }

    static func tcp(from source: [UInt8], to target: [UInt8]) -> [UInt8] {
        var segment: [UInt8] = [0xc0, 0, 0xc2, 0x10, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 2, 0xff, 0xff, 0, 0, 0, 0] + Array("rove!".utf8)
        let check = ~sum(source + target + [0, 6, 0, UInt8(segment.count)] + segment)
        segment[16] = UInt8(check >> 8); segment[17] = UInt8(check & 0xff)
        var header: [UInt8] = [0x45, 0, 0, UInt8(20 + segment.count), 0, 1, 0, 0, 64, 6, 0, 0] + source + target
        let head = ~sum(header)
        header[10] = UInt8(head >> 8); header[11] = UInt8(head & 0xff)
        return header + segment
    }

    static func main() {
        let device: [UInt8] = [10, 7, 1, 1], peer: [UInt8] = [10, 7, 0, 1]
        let sent = tcp(from: device, to: peer)
        guard let data = LoopbackPacket.reflected(Data(sent)) else { preconditionFailure("a packet for the peer comes back") }
        let back = [UInt8](data)
        precondition(Array(back[12..<16]) == peer && Array(back[16..<20]) == device, "it comes from the peer, to the device")
        precondition(sum(Array(back[..<20])) == 0xffff, "the IP checksum still holds")
        precondition(sum(peer + device + [0, 6, 0, UInt8(back.count - 20)] + back[20...]) == 0xffff, "the TCP checksum still holds")
        precondition(back[20...].elementsEqual(sent[20...]), "the contents are untouched")

        // A slice keeps its own indices; the first byte is not at 0.
        precondition(LoopbackPacket.reflected((Data([9]) + Data(sent)).dropFirst()) == data)

        // Anything else is dropped, never sent on.
        for stray in [tcp(from: device, to: [1, 1, 1, 1]), tcp(from: [192, 168, 1, 2], to: peer), tcp(from: peer, to: device),
                      [0x60] + sent.dropFirst(), Array(sent.prefix(19)), []] {
            precondition(LoopbackPacket.reflected(Data(stray)) == nil)
        }
        print("Loopback packets: all checks passed")
    }
}
