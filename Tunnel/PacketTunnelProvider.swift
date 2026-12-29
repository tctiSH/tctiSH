//
//  PacketTunnelProvider.swift
//  The loopback tunnel bundled with tctiSH, for builds that include it.
//
//  Copyright © 2026 Ara Adkins.
//

import NetworkExtension

/// A tunnel that sends everything addressed to 10.7.0.1 straight back to the
/// device and hence provides the loopback needed for JIT.
///
/// Only 10.7.0.1 is routed into the tunnel, while all other traffic is passed
/// through transparently.
///
/// Each packet that arrives has its source and destination swapped and is
/// written back: a connection from this device to 10.7.0.1 arrives at this
/// device as one from 10.7.0.1, and the replies are sent back the same way.
final class PacketTunnelProvider: NEPacketTunnelProvider {

    /// The address sent back to this device. The app looks for the device's
    /// debugging service there.
    static let loopbackAddress = "10.7.0.1"

    /// The tunnel interface's address. On 10.7.0.0/16, which is where the app
    /// expects a loopback to be, and the same as the app's
    /// `BundledTunnel.interfaceAddress`.
    static let interfaceAddress = "10.7.0.2"

    override func startTunnel(
        options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void
    ) {
        let ipv4 = NEIPv4Settings(
            addresses: [Self.interfaceAddress], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: Self.loopbackAddress, subnetMask: "255.255.255.255")
        ]

        // There's no server to name here, and naming 10.7.0.1 could have iOS route it around the
        // tunnel, which it does for a VPN's server. 127.0.0.1 is the usual placeholder for tunnels
        // without one.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.ipv4Settings = ipv4

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error {
                TunnelLog.error("tunnel: couldn't apply settings: \(error.localizedDescription)")
                completionHandler(error)
                return
            }

            TunnelLog.note("tunnel: started")
            self?.reflectPackets()
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason, completionHandler: @escaping () -> Void
    ) {
        TunnelLog.note("tunnel: stopped, reason \(reason.rawValue)")

        // The process can end as soon as this is answered, so the line is written first.
        TunnelLog.flush()
        completionHandler()
    }

    /// Reads what the system routes into the tunnel and writes it back
    /// reflected, for as long as the tunnel runs.
    private func reflectPackets() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }

            var reflected: [Data] = []
            var families: [NSNumber] = []
            reflected.reserveCapacity(packets.count)
            families.reserveCapacity(packets.count)

            for (packet, family) in zip(packets, protocols) {
                guard let swapped = Self.reflected(packet) else { continue }
                reflected.append(swapped)
                families.append(family)
            }

            if !reflected.isEmpty {
                packetFlow.writePackets(reflected, withProtocols: families)
            }
            reflectPackets()
        }
    }

    /// The packet with its source and destination addresses swapped, or nil to
    /// drop it.
    ///
    /// The checksums need no change. The IPv4 header checksum covers both
    /// addresses, and the TCP and UDP checksums cover them through the
    /// pseudo-header. Each is a sum, which swapping two of its terms leaves the
    /// same.
    static func reflected(_ packet: Data) -> Data? {
        var copy = packet
        let isReflectable = copy.withUnsafeMutableBytes { bytes in
            // IPv4 only, with at least a whole fixed header, and addressed to 10.7.0.1. Routing
            // sends nothing else here, so this only guards against the unexpected.
            guard bytes.count >= 20, bytes[0] >> 4 == 4,
                bytes[16] == 10, bytes[17] == 7, bytes[18] == 0, bytes[19] == 1
            else { return false }

            for offset in 12..<16 {
                bytes.swapAt(offset, offset + 4)
            }
            return true
        }
        return isReflectable ? copy : nil
    }
}
