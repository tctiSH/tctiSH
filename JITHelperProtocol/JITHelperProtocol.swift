//
//  JITHelperProtocol.swift
//  Vocabulary shared between tctiSH and its out-of-process JIT helper.
//
//  Copyright © 2026 Ara Adkins.
//

import Foundation

/// The request/response vocabulary spoken across the extension boundary.
///
/// This file is compiled into *both* targets so we have one definition shared
/// by both protocol paricipants.
///
/// Everything crossing the boundary travels as an `NSExtensionItem.userInfo`
/// dictionary, so everything here has to be property-list representable.
enum JITHelper {

    /// What the host is asking the helper to do.
    enum Operation: String {

        /// Attaches the debugger and answers QEMU's blessing traps.
        case enable
    }

    /// Whether the helper did the thing.
    enum Outcome: String {
        case succeeded
        case failed
    }

    // MARK: - Request

    /// What the host sends.
    struct Request {
        var operation: Operation

        /// How to reach the device, pairing file included: its contents, not
        /// its path, as the helper runs in a separate container, so nothing the
        /// host can name is reachable from there.
        var route: JitRoute?

        /// The process the debugger should attach to: the host, always.
        var targetPID: pid_t?

        init(operation: Operation, route: JitRoute? = nil, targetPID: pid_t? = nil) {
            self.operation = operation
            self.route = route
            self.targetPID = targetPID
        }

        var userInfo: [String: Any] {
            var info: [String: Any] = [Key.operation: operation.rawValue]
            if let route {
                info[Key.pairingData] = route.pairingData
                if let directAddress = route.directAddress {
                    info[Key.directAddress] = directAddress
                }
            }
            if let targetPID { info[Key.targetPID] = Int(targetPID) }
            return info
        }

        /// Recovers a request, or nil if this isn't one we understand.
        init?(userInfo: [AnyHashable: Any]?) {
            guard let raw = userInfo?[Key.operation] as? String,
                let operation = Operation(rawValue: raw)
            else {
                return nil
            }

            self.operation = operation
            self.route = (userInfo?[Key.pairingData] as? Data).map {
                JitRoute(pairingData: $0, directAddress: userInfo?[Key.directAddress] as? String)
            }
            self.targetPID = (userInfo?[Key.targetPID] as? Int).map(pid_t.init)
        }

        private enum Key {
            static let operation = "operation"
            static let pairingData = "pairingData"
            static let directAddress = "directAddress"
            static let targetPID = "targetPID"
        }
    }

    // MARK: - Reply

    /// What the helper sends back.
    struct Reply {
        var outcome: Outcome = .failed

        /// One line saying what happened, for the host's log and for the user.
        var detail: String = ""

        /// The helper's full transcript.
        var report: [String] = []

        /// The helper's reading of TXM presence.
        var txmPresent: Bool?

        /// Whether the developer disk image was already mounted. `status` only.
        var ddiMounted: Bool?

        /// Wall-clock time the operation took.
        var elapsed: TimeInterval = 0

        init() {}

        var userInfo: [String: Any] {
            var info: [String: Any] = [
                Key.outcome: outcome.rawValue,
                Key.detail: detail,
                Key.report: report,
                Key.elapsed: elapsed,
            ]
            if let txmPresent { info[Key.txmPresent] = txmPresent }
            if let ddiMounted { info[Key.ddiMounted] = ddiMounted }
            return info
        }

        /// Recovers a reply from what came back over the extension request.
        init?(replyItems: [Any]?) {
            guard let info = (replyItems?.first as? NSExtensionItem)?.userInfo,
                let raw = info[Key.outcome] as? String,
                let outcome = Outcome(rawValue: raw)
            else {
                return nil
            }

            self.outcome = outcome
            self.detail = info[Key.detail] as? String ?? ""
            self.report = info[Key.report] as? [String] ?? []
            self.txmPresent = info[Key.txmPresent] as? Bool
            self.ddiMounted = info[Key.ddiMounted] as? Bool
            self.elapsed = info[Key.elapsed] as? TimeInterval ?? 0
        }

        private enum Key {
            static let outcome = "outcome"
            static let detail = "detail"
            static let report = "report"
            static let txmPresent = "txmPresent"
            static let ddiMounted = "ddiMounted"
            static let elapsed = "elapsed"
        }
    }
}

/// How StikJIT reaches this device's debugging services: through the loopback
/// with the RemotePairing pairing file, or directly, with no loopback, with a
/// Classic pairing record.
struct JitRoute {

    /// Contents of the pairing file the route uses.
    var pairingData: Data

    /// This device's Wi-Fi or Personal Hotspot address for the direct route, or
    /// nil for the loopback.
    var directAddress: String?

    var isDirect: Bool { directAddress != nil }

    /// The route in a word, for logs.
    var name: String { isDirect ? "direct" : "loopback" }
}
