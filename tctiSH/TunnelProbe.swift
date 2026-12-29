//
//  TunnelProbe.swift
//  Detection for the loopback tunnel used to enable JIT on iOS 26+.
//
//  Copyright © 2026 Ara Adkins.
//

import Darwin
import Foundation
import Network

/// The outcome of a single probe, including how long it took to decide.
///
/// The timing matters: a live tunnel has been measured answering in ~70ms, so a
/// much slower "available" is a signal that the probe's assumptions are wrong.
enum TunnelProbeResult {
    case available(elapsed: TimeInterval)

    /// A tunnel known to be the loopback is up, but the device isn't answering
    /// through it. Known means the pinned tunnel, or one on 10.7.0.0/16: any
    /// other tunnel that fails could just as well be an unrelated VPN.
    case notAnswering(reason: String, elapsed: TimeInterval)

    case unavailable(reason: String, elapsed: TimeInterval)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// Whether a loopback is up, answering or not: one that answers, or a
    /// tunnel known to be the loopback that doesn't.
    var loopbackIsUp: Bool {
        switch self {
        case .available, .notAnswering: return true
        case .unavailable: return false
        }
    }
}

/// Checks whether the device's remote-service-discovery endpoint is reachable
/// through the loopback: an app that sends traffic for 10.7.0.1 straight back
/// to this device.
///
/// This is the first gate of JIT enablement: without the loopback there is no
/// way to attach a debugger, and we fall back to TCTI. Deliberately
/// reimplemented rather than borrowed from StikJIT as its probe is internal.
enum TunnelProbe {

    /// An up tunnel interface and its IPv4 address.
    typealias Interface = (name: String, address: String)

    /// The endpoint the loopback sends back to this device; matches StikJIT's
    /// defaults.
    static let defaultAddress = "10.7.0.1"
    static let defaultPort: UInt16 = 49152

    /// A port nothing on this device listens on.
    ///
    /// Through a real loopback, a connection to it is refused at once by this
    /// device. A proxy that completes every handshake itself accepts it, which
    /// gives it away: such a proxy also accepts on `defaultPort` without the
    /// device ever seeing the connection.
    static let controlPort: UInt16 = 1

    /// The network a loopback VPN puts its interface on, as a dotted prefix.
    ///
    /// The /16 rather than the endpoint's /24, as the two don't match.
    static let tunnelNetworkPrefix = "10.7."

    /// Guards a wedged endpoint, with the measured round trip on a live tunnel
    /// at ~7ms.
    static let defaultTimeout: TimeInterval = 0.5

    /// How long the connection to `controlPort` gets. A refusal through a live
    /// loopback comes back in milliseconds, and running out of time counts as a
    /// refusal, so this only bounds the wait.
    static let controlTimeout: TimeInterval = 0.25

    /// The pinned tunnel's address, or nil when Pinned Interface is off or its
    /// address is empty or not an IPv4 address.
    static var pinnedInterfaceAddress: String? {
        guard AppSetting.loopbackPinned.bool else { return nil }
        return normalizedAddress(AppSetting.loopbackPinnedAddress.string)
    }

    /// The address in the plain dotted form `getnameinfo` prints, or nil if it
    /// isn't a four-part IPv4 address.
    ///
    /// `IPv4Address` also reads forms such as "172.018.0.1", "0x0a.7.0.1" and
    /// "10.7.0.1%utun3", none of which would ever match an interface as typed,
    /// so the text is rebuilt from its bytes. Short forms such as "10.7" are
    /// refused rather than read as 10.0.0.7, which is unlikely to be what was
    /// meant.
    static func normalizedAddress(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.split(separator: ".").count == 4, let address = IPv4Address(trimmed) else {
            return nil
        }
        return address.rawValue.map { String($0) }.joined(separator: ".")
    }

    /// The up tunnels that could be the loopback: those in `tunnels`, less the
    /// ones iOS makes for IPv4 on IPv6-only cellular networks (464XLAT, on
    /// 192.0.0.0/29). Those are never a loopback, and an iPhone can keep them
    /// up all the time.
    static func candidateInterfaces(
        from tunnels: [Interface] = activeTunnelInterfaces()
    ) -> [Interface] {
        tunnels.filter { tunnel in
            let parts = tunnel.address.split(separator: ".").compactMap { UInt8($0) }
            let isTranslation =
                parts.count == 4 && parts[0] == 192 && parts[1] == 0 && parts[2] == 0
                && parts[3] < 8
            return !isTranslation
        }
    }

    /// The up `utun` interfaces and their IPv4 addresses, for diagnosis.
    static func activeTunnelInterfaces() -> [Interface] {
        var found: [Interface] = []

        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return found }
        defer { freeifaddrs(head) }

        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let socketAddress = interface.pointee.ifa_addr,
                socketAddress.pointee.sa_family == UInt8(AF_INET),
                (interface.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                let rawName = interface.pointee.ifa_name
            else {
                continue
            }

            let name = String(cString: rawName)
            guard name.hasPrefix("utun") else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(
                    socketAddress, socklen_t(socketAddress.pointee.sa_len),
                    &host, socklen_t(host.count),
                    nil, 0, NI_NUMERICHOST) == 0
            else {
                continue
            }

            found.append((name: name, address: String(cString: host)))
        }

        return found
    }

    /// Probes the tunnel endpoint, blocking until it answers or `timeout`
    /// elapses.
    static func probe(
        address: String = defaultAddress,
        port: UInt16 = defaultPort,
        timeout: TimeInterval = defaultTimeout
    ) -> TunnelProbeResult {
        let started = DispatchTime.now()
        func elapsed() -> TimeInterval {
            let ns = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
            return TimeInterval(ns) / 1_000_000_000
        }

        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let endpointPort = NWEndpoint.Port(rawValue: port)
        else {
            return .unavailable(reason: "invalid endpoint \(address):\(port)", elapsed: elapsed())
        }

        let outcome = ProbeOutcome()
        let semaphore = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "io.ara.ios.tctiSH.tunnel-probe")

        let connection = NWConnection(
            host: NWEndpoint.Host(address), port: endpointPort, using: .tcp)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if outcome.finish(reason: nil) { semaphore.signal() }

            case .failed(let error):
                if outcome.finish(reason: error.localizedDescription) { semaphore.signal() }

            // Reported when the path itself is unusable. Measured behavior with the tunnel down is
            // a timeout rather than this -- 10.7.0.1 routes out the default interface and the SYNs
            // are simply dropped -- but handle it anyway for the cases where the network does say
            // no.
            case .waiting(let error):
                if outcome.finish(reason: "waiting: \(error.localizedDescription)") {
                    semaphore.signal()
                }

            default:
                break
            }
        }
        connection.start(queue: queue)

        if semaphore.wait(timeout: .now() + max(timeout, 0.01)) == .timedOut {
            _ = outcome.finish(reason: "timed out after \(Int(timeout * 1000))ms")
        }

        connection.stateUpdateHandler = nil
        connection.cancel()

        if let reason = outcome.reason {
            return .unavailable(reason: reason, elapsed: elapsed())
        }
        return .available(elapsed: elapsed())
    }

    /// Probes the loopback and reports what happened to the log.
    ///
    /// The gate in front of anything that needs the loopback: JIT enablement at
    /// launch, removing DDIs from the debug tools, and the Get JIT Route
    /// action. Each gives up on an unavailable result rather than wait for
    /// StikJIT to fail more obscurely.
    @discardableResult
    static func probeAndReport() -> TunnelProbeResult {
        let tunnels = activeTunnelInterfaces()

        // Log every tunnel, 464XLAT ones included: this is how we learn what a loopback app's
        // interface looks like.
        let summary =
            tunnels.isEmpty
            ? "none"
            : tunnels.map { "\($0.name)=\($0.address)" }.joined(separator: " ")
        Log.network.note("tunnel: utun interfaces: \(summary)")

        // Whether a tunnel is known to be the loopback. If one is, a failed probe means the
        // loopback is up but not answering; if not, it means there is no loopback.
        let loopbackIdentified: Bool

        // The bundled tunnel, when it's up, is the loopback whatever is pinned: it's tctiSH's, so
        // whoever turned it on meant it for JIT.
        #if TCTISH_TUNNEL
            let bundledIsUp = tunnels.contains { $0.address == BundledTunnel.interfaceAddress }
            let overridesPin =
                bundledIsUp && pinnedInterfaceAddress != BundledTunnel.interfaceAddress
        #else
            let overridesPin = false
        #endif

        if let pinned = pinnedInterfaceAddress, !overridesPin {
            // Pinned in Settings: with that tunnel down there is no loopback, so don't wait on the
            // probe. Matched against every tunnel, as pinning one is a deliberate choice.
            guard tunnels.contains(where: { $0.address == pinned }) else {
                Log.network.note("tunnel: nothing at \(pinned), so not probing")
                return .unavailable(reason: "no tunnel interface at \(pinned)", elapsed: 0)
            }
            loopbackIdentified = true
        } else {
            if overridesPin, let pinned = pinnedInterfaceAddress {
                Log.network.note("tunnel: bundled tunnel is up, so ignoring the pin on \(pinned)")
            } else if AppSetting.loopbackPinned.bool {
                Log.network.note(
                    "tunnel: pinned address isn't an IPv4 address, so using any tunnel")
            }

            let candidates = candidateInterfaces(from: tunnels)
            guard !candidates.isEmpty else {
                return .unavailable(reason: "no tunnel interface", elapsed: 0)
            }

            // A loopback VPN's interface is on 10.7.0.0/16. Other loopbacks, such as a proxy app
            // with a loopback rule, look no different from another interface, so with any tunnel up
            // the endpoint is probed. That waits out the timeout when the only tunnel is something
            // else, which pinning avoids.
            loopbackIdentified = candidates.contains { $0.address.hasPrefix(tunnelNetworkPrefix) }
            if !loopbackIdentified {
                Log.network.note("tunnel: nothing on 10.7.0.0/16, probing anyway")
            }
        }

        /// A failure, as whichever result it is given what is known about the
        /// tunnels.
        func failed(_ reason: String, elapsed: TimeInterval) -> TunnelProbeResult {
            loopbackIdentified
                ? .notAnswering(reason: reason, elapsed: elapsed)
                : .unavailable(reason: reason, elapsed: elapsed)
        }

        switch probe() {
        case .available(let elapsed):
            // Accepted, but perhaps by a proxy rather than by this device: such a proxy accepts the
            // control port too, where this device refuses it.
            if case .available = probe(port: controlPort, timeout: controlTimeout) {
                let reason =
                    "port \(controlPort) accepted too, so something on the way accepts every "
                    + "connection rather than sending it back to this device"
                Log.network.note("tunnel: \(defaultAddress):\(defaultPort) accepted, but \(reason)")
                return failed(reason, elapsed: elapsed)
            }

            Log.network.note(
                String(
                    format: "tunnel: %@:%u reachable in %.1fms",
                    defaultAddress, UInt32(defaultPort), elapsed * 1000))
            return .available(elapsed: elapsed)

        case .notAnswering(let reason, let elapsed), .unavailable(let reason, let elapsed):
            Log.network.note(
                String(
                    format: "tunnel: %@:%u unreachable after %.1fms (%@)",
                    defaultAddress, UInt32(defaultPort), elapsed * 1000, reason))
            return failed(reason, elapsed: elapsed)
        }
    }
}

/// Guards against the connection reporting twice, or reporting after we've
/// given up.
private final class ProbeOutcome {
    private let lock = NSLock()
    private var isFinished = false
    private var storedReason: String?

    var reason: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedReason
    }

    /// Records the first outcome to arrive; returns whether this call was the
    /// one that settled it.
    func finish(reason: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard !isFinished else { return false }
        isFinished = true
        storedReason = reason
        return true
    }
}
