// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The two ends of the loopback tunnel. The JIT helper connects to `peer`, and the packets come back to this device as if
/// `peer` had sent them: iOS's debugging service refuses connections that come from the device itself.
enum LoopbackAddress {
    static let device = "10.7.1.1"
    static let peer = "10.7.0.1"
}

enum LoopbackPacket {
    private static let device: [UInt8] = [10, 7, 1, 1]
    private static let peer: [UInt8] = [10, 7, 0, 1]

    /// `packet` turned around, or nil when it is not IPv4 from `device` to `peer`. Swapping the two addresses leaves every
    /// checksum as it was, because each is a sum over both.
    static func reflected(_ packet: Data) -> Data? {
        var bytes = [UInt8](packet)
        guard bytes.count >= 20, bytes[0] >> 4 == 4,
              bytes[12..<16].elementsEqual(device), bytes[16..<20].elementsEqual(peer) else { return nil }
        bytes.replaceSubrange(12..<20, with: peer + device)
        return Data(bytes)
    }
}
