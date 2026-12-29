//
//  NetworkShortcuts.swift
//  Shortcuts actions for how JIT reaches this device: Direct Connect, and the
//  bundled tunnel in builds that include it.
//
//  Copyright © 2026 Ara Adkins.
//

import AppIntents
import Foundation

#if TCTISH_TUNNEL
    import NetworkExtension
#endif

// MARK: - Direct Connect

struct SetDirectConnectIntent: SwitchIntent {
    static let title: LocalizedStringResource = "Set Direct Connect"
    static let description: IntentDescription? = IntentDescription(
        "Turns Direct Connect on or off. While it's on and working, JIT reaches this device's debugging service with no loopback."
    )

    // Not from the lock screen: it decides how this device's debugging service is reached.
    static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

    @Parameter(title: "Operation", default: .turn)
    var operation: SwitchOperation

    @Parameter(title: "State", default: .on)
    var state: SwitchState

    static var parameterSummary: some ParameterSummary {
        Switch(\.$operation) {
            Case(.toggle) {
                Summary("\(\.$operation) Direct Connect")
            }
            DefaultCase {
                Summary("\(\.$operation) Direct Connect \(\.$state)")
            }
        }
    }

    init() {}

    init(operation: SwitchOperation) {
        self.operation = operation
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        Log.network.note("shortcut: Set Direct Connect")
        try refuseUnlessAllowed()
        let current = AppSetting.directConnect.bool
        let isOn = target(from: current)

        // Already so: nothing to do, and repeating it would let a route known to fail be tried
        // again, and bring back an offer of JIT that was turned down.
        guard isOn != current else { return .result(value: isOn) }

        if isOn, !DirectLockdown.hasPairing {
            throw ActionError(
                "Direct Connect needs a Classic pairing file. Choose one in tctiSH, under Settings > Network > JIT."
            )
        }

        JitRoute.setDirectConnect(isOn)
        return .result(value: isOn)
    }
}

/// How JIT would reach this device's debugging service.
enum JitRouteKind: String, AppEnum {
    case directConnect
    case loopback
    case unavailable

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "JIT Route"

    static let caseDisplayRepresentations: [JitRouteKind: DisplayRepresentation] = [
        .directConnect: "Direct Connect",
        .loopback: "Loopback",
        .unavailable: "None",
    ]
}

struct GetJitRouteIntent: TctishIntent {
    static let title: LocalizedStringResource = "Get JIT Route"
    static let description: IntentDescription? = IntentDescription(
        "Gets the current route used for JIT, if any."
    )

    func perform() async throws -> some IntentResult & ReturnsValue<JitRouteKind> {
        // Says what follows is a question, not JIT being set up.
        Log.network.note("shortcut: Get JIT Route")
        try refuseUnlessAllowed()

        // The same checks JIT makes. They block, for up to a couple of seconds when nothing
        // answers, so they run on a dispatch queue rather than hold a Swift concurrency thread.
        let kind = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let route = JitRoute.reachable()
                continuation.resume(
                    returning: route.map { $0.isDirect ? .directConnect : .loopback }
                        ?? JitRouteKind.unavailable)
            }
        }
        return .result(value: kind)
    }
}

// MARK: - The bundled tunnel

#if TCTISH_TUNNEL
    struct SetLoopbackTunnelIntent: SwitchIntent {
        static let title: LocalizedStringResource = "Set tctiSH Loopback"
        static let description: IntentDescription? = IntentDescription(
            "Turns tctiSH Loopback on or off, and waits for the change to apply. Turning it on selects it in VPN settings. It must first be added to VPN settings in tctiSH, under Settings > Network > JIT."
        )

        // Not from the lock screen: it changes this device's VPN.
        static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

        @Parameter(title: "Operation", default: .turn)
        var operation: SwitchOperation

        @Parameter(title: "State", default: .on)
        var state: SwitchState

        static var parameterSummary: some ParameterSummary {
            Switch(\.$operation) {
                Case(.toggle) {
                    Summary("\(\.$operation) tctiSH Loopback")
                }
                DefaultCase {
                    Summary("\(\.$operation) tctiSH Loopback \(\.$state)")
                }
            }
        }

        init() {}

        init(operation: SwitchOperation) {
            self.operation = operation
        }

        @MainActor
        func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
            Log.network.note("shortcut: Set tctiSH Loopback")
            try refuseUnlessAllowed()

            // Adding it asks the user first, with a prompt that can't be answered from the
            // background, where actions usually run. It only needs doing once, so it is left to
            // Settings, and turning off an entry that isn't there has nothing to do.
            guard let status = try await loopbackStatus() else {
                guard target(from: false) else { return .result(value: false) }
                throw ActionError(
                    "tctiSH Loopback isn't in VPN settings yet. Add it in tctiSH, under Settings > Network > JIT."
                )
            }

            // By the status alone: the switch's last request isn't where the tunnel is.
            let current = BundledTunnel.isRunning(status)
            let isOn = target(from: current)
            guard isOn != current else { return .result(value: isOn) }

            try await BundledTunnel.setRunning(isOn)
            do {
                return .result(value: try await BundledTunnel.waitUntil(running: isOn))
            } catch {
                throw ActionError("tctiSH Loopback didn't connect.")
            }
        }
    }

    struct SetStartForJitIntent: SwitchIntent {
        static let title: LocalizedStringResource = "Set Start for JIT"
        static let description: IntentDescription? = IntentDescription(
            "Turns Start for JIT on or off. While it's on, tctiSH turns on tctiSH Loopback as it launches, when JIT needs it."
        )

        // Not from the lock screen: it decides whether tctiSH turns on a VPN.
        static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

        @Parameter(title: "Operation", default: .turn)
        var operation: SwitchOperation

        @Parameter(title: "State", default: .on)
        var state: SwitchState

        static var parameterSummary: some ParameterSummary {
            Switch(\.$operation) {
                Case(.toggle) {
                    Summary("\(\.$operation) Start for JIT")
                }
                DefaultCase {
                    Summary("\(\.$operation) Start for JIT \(\.$state)")
                }
            }
        }

        @MainActor
        func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
            Log.network.note("shortcut: Set Start for JIT")
            try refuseUnlessAllowed()
            let isOn = target(from: AppSetting.tunnelStartsForJit.bool)
            BundledTunnel.setStartsForJit(isOn)
            return .result(value: isOn)
        }
    }

    /// What tctiSH Loopback is doing, in VPN settings' words, or that it isn't
    /// there.
    enum LoopbackTunnelStatus: String, AppEnum {
        case connected
        case connecting
        case disconnecting
        case notConnected
        case notAdded

        static let typeDisplayRepresentation: TypeDisplayRepresentation =
            "tctiSH Loopback Status"

        static let caseDisplayRepresentations: [LoopbackTunnelStatus: DisplayRepresentation] = [
            .connected: "Connected",
            .connecting: "Connecting",
            .disconnecting: "Disconnecting",
            .notConnected: "Not Connected",
            .notAdded: "Not Added",
        ]

        /// The status of an entry, or nil for none.
        init(_ status: NEVPNStatus?) {
            switch status {
            case nil: self = .notAdded
            case .connected: self = .connected
            case .connecting, .reasserting: self = .connecting
            case .disconnecting: self = .disconnecting
            default: self = .notConnected
            }
        }
    }

    struct GetLoopbackTunnelIntent: TctishIntent {
        static let title: LocalizedStringResource = "Get tctiSH Loopback Status"
        static let description: IntentDescription? = IntentDescription(
            "Gets the state of the app's loopback tunnel."
        )

        @MainActor
        func perform() async throws -> some IntentResult & ReturnsValue<LoopbackTunnelStatus> {
            Log.network.note("shortcut: Get tctiSH Loopback Status")
            try refuseUnlessAllowed()
            return .result(value: LoopbackTunnelStatus(try await loopbackStatus()))
        }
    }

    /// tctiSH Loopback's status once settled, or nil if it isn't in VPN
    /// settings, with a failure to read them said the way Shortcuts shows it.
    @MainActor
    private func loopbackStatus() async throws -> NEVPNStatus? {
        do {
            return try await BundledTunnel.loadSettled()
        } catch {
            throw ActionError("tctiSH couldn't read VPN settings.")
        }
    }
#endif
