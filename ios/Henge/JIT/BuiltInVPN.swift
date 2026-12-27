// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import NetworkExtension

/// The app's own local VPN (ios/LoopbackTunnel), on only while JIT is being turned on. Builds signed with a paid
/// developer account carry it; without it, JIT on the device needs LocalDevVPN.
@MainActor
enum BuiltInVPN {
    private static let providerID = (Bundle.main.bundleIdentifier ?? "") + ".LoopbackTunnel"

    nonisolated static let isAvailable: Bool = {
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugIns.appendingPathComponent("LoopbackTunnel.appex").path)
    }()

    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// Returns once the VPN is up. The first time, iOS asks to allow it and for the passcode.
    static func connect() async throws {
        let manager = try await savedManager() ?? NETunnelProviderManager()
        let connection = manager.connection
        if manager.isEnabled, connection.status == .connected { return }

        let tunnel = NETunnelProviderProtocol()
        tunnel.providerBundleIdentifier = providerID
        tunnel.serverAddress = "This device"
        manager.protocolConfiguration = tunnel
        manager.localizedDescription = "Rove"
        manager.isEnabled = true
        do {
            try await manager.saveToPreferences()
        } catch let error as NEVPNError where error.code == .configurationReadWriteFailed {
            throw Failure(errorDescription: "Rove needs its local VPN to turn JIT on. Try again and tap Allow.")
        }
        // A configuration can only start once it has been read back.
        try await manager.loadFromPreferences()
        let deadline = ContinuousClock.now + .seconds(15)
        // A retry can come while the last connection is still closing.
        while manager.connection.status == .disconnecting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try manager.connection.startVPNTunnel()

        while manager.connection.status != .connected {
            guard ContinuousClock.now < deadline else {
                HengeLog.log("jit", "the local VPN did not connect (status \(manager.connection.status.rawValue))")
                manager.connection.stopVPNTunnel()
                throw Failure(errorDescription: "Rove's local VPN did not connect. Turn off any other VPN, then try again.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        HengeLog.log("jit", "local VPN connected")
    }

    static func disconnect() {
        guard isAvailable else { return }
        Task {
            guard let connection = try? await savedManager()?.connection,
                  connection.status != .disconnected, connection.status != .invalid else { return }
            connection.stopVPNTunnel()
            HengeLog.log("jit", "local VPN disconnected")
        }
    }

    private static func savedManager() async throws -> NETunnelProviderManager? {
        try await NETunnelProviderManager.loadAllFromPreferences().first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
        }
    }
}
