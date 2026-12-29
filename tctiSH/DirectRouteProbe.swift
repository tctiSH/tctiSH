//
//  DirectRouteProbe.swift
//  Reaching this device's developer services with no loopback.
//
//  Copyright © 2026 Ara Adkins.
//

import Darwin
import Foundation

/// Tries reaching this device's lockdown and RemotePairing services with no
/// loopback tunnel active, and reports any answers. It is used by Debug Tools.
/// Direct Connect uses its local address and mapped connection to reach
/// lockdownd; the rest only report.
enum DirectRouteProbe {
    enum Method: CaseIterable {
        case plain
        case plainOnLoopback
        case mapped
        case mappedOnLoopback

        var isMapped: Bool { self == .mapped || self == .mappedOnLoopback }
        var isBound: Bool { self == .plainOnLoopback || self == .mappedOnLoopback }

        var name: String {
            switch self {
            case .plain: return "IPv4"
            case .plainOnLoopback: return "IPv4 on lo0"
            case .mapped: return "mapped"
            case .mappedOnLoopback: return "mapped on lo0"
            }
        }
    }

    /// A service tried, and how it is asked to answer.
    enum Service: CaseIterable {

        /// lockdownd, asked `QueryType`, which needs no pairing.
        case lockdown

        /// RemotePairing, sent the handshake JIT starts with, which needs no
        /// pairing file either.
        case remotePairing

        var port: UInt16 {
            switch self {
            case .lockdown: return 62078
            case .remotePairing: return 49152
            }
        }

        var name: String {
            switch self {
            case .lockdown: return "lockdown"
            case .remotePairing: return "RemotePairing"
            }
        }
    }

    /// An address to try, and where it came from.
    struct Target {
        var label: String
        var address: in_addr

        /// Whether it is one of this device's interfaces, which is what the
        /// trial is about, rather than a comparison.
        var isLocal: Bool

        /// The methods worth trying: only the plain one for the comparisons.
        var methods: [Method] { isLocal ? Method.allCases : [.plain] }
    }

    static let connectTimeout: TimeInterval = 0.6
    static let replyTimeout: TimeInterval = 1

    /// The longest reply read, which is far more than either service sends to
    /// these requests.
    private static let replyLimit = 64 << 10

    /// Where the last report is written, beside the logs, so it is pulled with
    /// them.
    static var reportURL: URL {
        LogFile.directory.appendingPathComponent("direct-route-probe.txt")
    }

    /// Runs every attempt, logs each, and writes and returns the report.
    ///
    /// Blocks while it runs. An attempt that is refused ends at once, but one
    /// accepted and then left unanswered takes `connectTimeout` and
    /// `replyTimeout`, so a run can take tens of seconds. Never call it on the
    /// main thread.
    @discardableResult
    static func run() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersionString
        let tunnels = TunnelProbe.activeTunnelInterfaces()
            .map { "\($0.name) \($0.address)" }.joined(separator: ", ")
        let targets = targets()
        let local = targets.filter(\.isLocal).map(\.label).joined(separator: ", ")

        var lines = [
            "Direct route probe, \(Date())",
            "iOS \(version)",
            "Tunnels up: \(tunnels.isEmpty ? "none" : tunnels)",
            "Local addresses: \(local.isEmpty ? "none" : local)",
            "",
        ]

        var reached: [Service: [String]] = [:]
        for target in targets {
            for service in Service.allCases {
                for method in target.methods {
                    let outcome = attempt(service, at: target.address, method: method)
                    let line =
                        "\(target.label) \(service.name) :\(service.port) (\(method.name)): \(outcome.text)"
                    Log.network.note("direct: \(line)")
                    lines.append(line)

                    if outcome.answered, target.isLocal {
                        reached[service, default: []].append("\(target.label) (\(method.name))")
                    }
                }
            }
        }

        let summary = Service.allCases.map { service in
            guard !local.isEmpty else { return "\(service.name): no local address to try" }
            let ways = reached[service] ?? []
            return ways.isEmpty
                ? "\(service.name): not reached directly"
                : "\(service.name): reached directly via \(ways.joined(separator: ", "))"
        }

        // At both ends: the viewer opens at the end, and the file is read from the start.
        let report = (summary + [""] + lines + [""] + summary).joined(separator: "\n") + "\n"

        try? FileManager.default.createDirectory(
            at: LogFile.directory, withIntermediateDirectories: true)
        try? report.write(to: reportURL, atomically: true, encoding: .utf8)
        return report
    }

    // MARK: Targets

    /// This device's addresses lockdownd accepts connections from: IPv4 on an
    /// interface that is up, not loopback, not point-to-point, and not a tunnel
    /// or cellular. Then the comparisons.
    static func targets() -> [Target] {
        var found: [Target] = []

        var head: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&head) == 0, let first = head {
            defer { freeifaddrs(head) }

            for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let flags = Int32(interface.pointee.ifa_flags)
                guard let socketAddress = interface.pointee.ifa_addr,
                    socketAddress.pointee.sa_family == UInt8(AF_INET),
                    flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0
                else { continue }

                let name = String(cString: interface.pointee.ifa_name)
                guard !["utun", "ipsec", "pdp_ip"].contains(where: { name.hasPrefix($0) }) else {
                    continue
                }

                let address = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr
                }

                // Kept, but marked: a network with no DHCP leaves Wi-Fi with only one of these, and
                // whether lockdownd accepts it is part of the question.
                let bytes = withUnsafeBytes(of: address.s_addr) { Array($0) }
                let isLinkLocal = bytes[0] == 169 && bytes[1] == 254

                found.append(
                    Target(
                        label: "\(name) \(text(address))\(isLinkLocal ? " (link-local)" : "")",
                        address: address, isLocal: true))
            }
        }

        for (label, dotted) in [
            ("loopback \(TunnelProbe.defaultAddress)", TunnelProbe.defaultAddress),
            ("127.0.0.1", "127.0.0.1"),
        ] {
            var address = in_addr()
            if inet_pton(AF_INET, dotted, &address) == 1 {
                found.append(Target(label: label, address: address, isLocal: false))
            }
        }
        return found
    }

    /// The local address the direct route uses: Wi-Fi's if it has one, then any
    /// other, link-local addresses last. Nil if there is none.
    static func localAddress() -> Target? {
        let local = targets().filter(\.isLocal)
        let preferred = local.filter { !$0.label.contains("link-local") }
        return preferred.first { $0.label.hasPrefix("en0 ") } ?? preferred.first ?? local.first
    }

    static func text(_ address: in_addr) -> String {
        var address = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
        return String(cString: buffer)
    }

    // MARK: Attempts

    /// What one attempt came to.
    struct Outcome {
        var text: String

        /// Whether the service itself answered, refusing included, rather than
        /// just something accepting the connection.
        var answered: Bool
    }

    static func attempt(_ service: Service, at address: in_addr, method: Method) -> Outcome {
        let started = DispatchTime.now()
        func milliseconds() -> String {
            let elapsed = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
            return String(format: "%.1fms", Double(elapsed) / 1e6)
        }

        let descriptor: Int32
        switch connect(to: address, port: service.port, method: method) {
        case .failed(let reason):
            return Outcome(text: "\(reason) after \(milliseconds())", answered: false)
        case .connected(let connected):
            descriptor = connected
        }
        defer { close(descriptor) }
        let connectedIn = milliseconds()

        var outcome: Outcome
        switch service {
        case .lockdown:
            outcome = queryType(over: descriptor)
        case .remotePairing:
            outcome = shakeHands(over: descriptor)
        }
        outcome.text = "connected in \(connectedIn), \(outcome.text), \(milliseconds()) in all"
        return outcome
    }

    /// Asks lockdownd what it is: a 32-bit big-endian length, then an XML
    /// property list, each way. Any such reply is lockdownd answering, whether
    /// with its type or with an error.
    private static func queryType(over descriptor: Int32) -> Outcome {
        let request: [String: Any] = ["Label": "tctiSH", "Request": "QueryType"]
        guard
            let body = try? PropertyListSerialization.data(
                fromPropertyList: request, format: .xml, options: 0)
        else { return Outcome(text: "couldn't encode the request", answered: false) }

        let length = UInt32(body.count).bigEndian
        let frame = withUnsafeBytes(of: length) { Data($0) } + body
        if let reason = send(frame, over: descriptor) {
            return Outcome(text: reason, answered: false)
        }

        let deadline = Date().addingTimeInterval(replyTimeout)
        let header: Data
        switch read(4, from: descriptor, until: deadline) {
        case .read(let data): header = data
        case let stopped: return Outcome(text: "reply \(stopped)", answered: false)
        }

        let replyLength = header.reduce(0) { $0 << 8 | Int($1) }
        guard replyLength > 0, replyLength <= replyLimit else {
            return Outcome(text: "replied with a length of \(replyLength)", answered: false)
        }
        let reply: Data
        switch read(replyLength, from: descriptor, until: deadline) {
        case .read(let data): reply = data
        case let stopped:
            return Outcome(text: "reply of \(replyLength) bytes \(stopped)", answered: false)
        }

        guard
            let plist = try? PropertyListSerialization.propertyList(from: reply, format: nil)
                as? [String: Any]
        else {
            return Outcome(text: "replied with \(replyLength) bytes, not a plist", answered: false)
        }

        if let type = plist["Type"] as? String {
            return Outcome(text: "replied Type = \(type)", answered: true)
        }
        if let error = plist["Error"] {
            return Outcome(text: "replied Error = \(error)", answered: true)
        }
        let keys = plist.keys.sorted().joined(separator: ", ")
        return Outcome(text: "replied with keys \(keys)", answered: true)
    }

    /// Sends RemotePairing's opening handshake, and reads what comes back:
    /// "RPPairing", a 16-bit big-endian length, then JSON, each way.
    private static func shakeHands(over descriptor: Int32) -> Outcome {
        let request: [String: Any] = [
            "handshake": [
                "_0": [
                    "hostOptions": ["attemptPairVerify": true],
                    "wireProtocolVersion": 19,
                ]
            ]
        ]
        let message: [String: Any] = [
            "message": ["plain": ["_0": ["request": ["_0": request]]]],
            "originatedBy": "host",
            "sequenceNumber": 0,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: message, options: .sortedKeys)
        else { return Outcome(text: "couldn't encode the handshake", answered: false) }

        let magic = Data("RPPairing".utf8)
        let frame = magic + Data([UInt8(json.count >> 8), UInt8(json.count & 0xff)]) + json
        if let reason = send(frame, over: descriptor) {
            return Outcome(text: reason, answered: false)
        }

        let deadline = Date().addingTimeInterval(replyTimeout)
        let start: Data
        switch read(magic.count + 2, from: descriptor, until: deadline) {
        case .read(let data): start = data
        case let stopped: return Outcome(text: "reply \(stopped)", answered: false)
        }
        guard start.prefix(magic.count) == magic else {
            let shown = start.map { String(format: "%02x", $0) }.joined()
            return Outcome(text: "replied without the magic: \(shown)", answered: false)
        }

        let replyLength =
            Int(start[start.startIndex + magic.count]) << 8
            | Int(start[start.startIndex + magic.count + 1])
        switch read(replyLength, from: descriptor, until: deadline) {
        case .read(let body):
            let shown = String(decoding: body.prefix(160), as: UTF8.self)
            return Outcome(
                text: "replied RPPairing, \(replyLength) bytes: \(shown)", answered: true)
        case let stopped:
            return Outcome(
                text: "replied RPPairing, body of \(replyLength) bytes \(stopped)", answered: true)
        }
    }

    // MARK: Sockets

    /// A connected, non-blocking socket, or why there isn't one.
    enum Connection {
        case connected(Int32)
        case failed(String)
    }

    static func connect(to address: in_addr, port: UInt16, method: Method) -> Connection {
        let family = method.isMapped ? AF_INET6 : AF_INET
        let descriptor = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { return .failed("socket: \(errorText())") }

        func fail(_ step: String) -> Connection {
            let reason = "\(step): \(errorText())"
            close(descriptor)
            return .failed(reason)
        }

        var one: Int32 = 1
        var zero: Int32 = 0
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, size) == 0 else {
            return fail("SO_NOSIGPIPE")
        }

        if method.isMapped {
            guard setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &zero, size) == 0 else {
                return fail("IPV6_V6ONLY")
            }
        }

        if method.isBound {
            // Zero would mean no binding at all, which another method already tries.
            var loopback = Int32(if_nametoindex("lo0"))
            guard loopback != 0 else {
                close(descriptor)
                return .failed("no lo0 to bind to")
            }

            let bound =
                method.isMapped
                ? setsockopt(descriptor, IPPROTO_IPV6, IPV6_BOUND_IF, &loopback, size)
                : setsockopt(descriptor, IPPROTO_IP, IP_BOUND_IF, &loopback, size)
            guard bound == 0 else { return fail(method.isMapped ? "IPV6_BOUND_IF" : "IP_BOUND_IF") }
        }

        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return fail("O_NONBLOCK")
        }

        let result: Int32
        if method.isMapped {
            // ::ffff:a.b.c.d
            var destination = sockaddr_in6()
            destination.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            destination.sin6_family = sa_family_t(AF_INET6)
            destination.sin6_port = port.bigEndian
            withUnsafeMutableBytes(of: &destination.sin6_addr) { bytes in
                bytes[10] = 0xff
                bytes[11] = 0xff
                withUnsafeBytes(of: address.s_addr) { ipv4 in
                    for index in 0..<4 { bytes[12 + index] = ipv4[index] }
                }
            }
            result = withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var destination = sockaddr_in()
            destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = port.bigEndian
            destination.sin_addr = address
            result = withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        if result != 0 {
            guard errno == EINPROGRESS else { return fail("connect") }

            var poller = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&poller, 1, Int32(connectTimeout * 1000))
            guard ready > 0 else {
                if ready == 0 {
                    close(descriptor)
                    return .failed("timed out connecting")
                }
                return fail("poll")
            }

            var pending: Int32 = 0
            var length = size
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &pending, &length) == 0 else {
                return fail("SO_ERROR")
            }
            guard pending == 0 else {
                errno = pending
                return fail("connect")
            }
        }
        return .connected(descriptor)
    }

    /// Writes all of `data`, or says why it couldn't.
    private static func send(_ data: Data, over descriptor: Int32) -> String? {
        var remaining = data[...]
        let deadline = Date().addingTimeInterval(replyTimeout)
        while !remaining.isEmpty {
            let written = remaining.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            if written > 0 {
                remaining = remaining.dropFirst(written)
                continue
            }
            guard written < 0, errno == EAGAIN || errno == EINTR else {
                return "write: \(errorText())"
            }
            guard wait(for: POLLOUT, on: descriptor, until: deadline) else {
                return "timed out writing"
            }
        }
        return nil
    }

    /// How a read went: the bytes asked for, or why it stopped short and how
    /// far it got. Described as it would follow "reply".
    private enum ReadResult: CustomStringConvertible {
        case read(Data)
        case timedOut(after: Int)
        case closed(after: Int)
        case failed(String, after: Int)

        var description: String {
            switch self {
            case .read(let data): return "read in full (\(data.count) bytes)"
            case .timedOut(let count): return "timed out after \(count) bytes"
            case .closed(let count): return "closed after \(count) bytes"
            case .failed(let reason, let count): return "failed after \(count) bytes: \(reason)"
            }
        }
    }

    /// Reads exactly `count` bytes, or says why it couldn't.
    private static func read(_ count: Int, from descriptor: Int32, until deadline: Date)
        -> ReadResult
    {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < count {
            let wanted = min(buffer.count, count - data.count)
            let got = Darwin.read(descriptor, &buffer, wanted)
            if got > 0 {
                data.append(contentsOf: buffer[0..<got])
                continue
            }
            if got == 0 { return .closed(after: data.count) }
            guard errno == EAGAIN || errno == EINTR else {
                return .failed(errorText(), after: data.count)
            }
            guard wait(for: POLLIN, on: descriptor, until: deadline) else {
                return .timedOut(after: data.count)
            }
        }
        return .read(data)
    }

    /// Waits for `event` on the socket until the deadline. Whether it came, or
    /// the socket closed or failed, which the next read or write reports.
    private static func wait(for event: Int32, on descriptor: Int32, until deadline: Date) -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        var poller = pollfd(fd: descriptor, events: Int16(event), revents: 0)
        return poll(&poller, 1, Int32(remaining * 1000)) > 0
    }

    private static func errorText() -> String {
        "\(String(cString: strerror(errno))) (\(errno))"
    }
}
