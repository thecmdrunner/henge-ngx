// SPDX-License-Identifier: GPL-2.0-or-later
import NetworkExtension

/// The app's own local VPN, which lets the JIT helper reach this device's debugging service. It carries one address,
/// 10.7.0.1, and sends its packets straight back. It opens no connection, and all other traffic stays outside it.
final class LoopbackTunnelProvider: NEPacketTunnelProvider {
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let ipv4 = NEIPv4Settings(addresses: [LoopbackAddress.device], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: LoopbackAddress.peer, subnetMask: "255.255.255.255")]
        ipv4.excludedRoutes = [.default()]
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: LoopbackAddress.peer)
        settings.ipv4Settings = ipv4
        setTunnelNetworkSettings(settings) { [weak self] error in
            if error == nil { self?.reflect() }
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    private func reflect() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            let back = packets.compactMap(LoopbackPacket.reflected)
            if !back.isEmpty {
                packetFlow.writePackets(back, withProtocols: Array(repeating: NSNumber(value: AF_INET), count: back.count))
            }
            reflect()
        }
    }
}
