//
//  JitRoute.swift
//  Which route JIT takes this time.
//
//  Copyright © 2026 Ara Adkins.
//

import Foundation

extension JitRoute {

    /// Whether Direct Connect is on with its Classic pairing file, which is all
    /// it needs set up. Says nothing about whether it works now.
    static var isDirectSetUp: Bool {
        AppSetting.directConnect.bool && DirectLockdown.hasPairing
    }

    /// The direct route, when Direct Connect is set up, hasn't failed, and
    /// where lockdownd responds. Asking takes a millisecond or two usually, and
    /// under two seconds when it doesn't. Not on the main thread.
    static func direct() -> JitRoute? {
        guard AppSetting.directConnect.bool,
            let pairingData = try? Data(contentsOf: DirectLockdown.pairingURL)
        else { return nil }

        guard let local = DirectRouteProbe.localAddress() else {
            Log.network.note("direct: no Wi-Fi or Personal Hotspot address, so using the loopback")
            return nil
        }

        let answer = DirectRouteProbe.attempt(.lockdown, at: local.address, method: .mapped)
        guard answer.answered else {
            Log.network.note(
                "direct: lockdown at \(local.label) didn't answer (\(answer.text)), so using the loopback"
            )
            return nil
        }

        let route = JitRoute(
            pairingData: pairingData, directAddress: DirectRouteProbe.text(local.address))
        guard !DirectFailure.rules(out: route) else {
            Log.network.note("direct: failed here last time, so using the loopback, which is up")
            return nil
        }
        return route
    }

    /// The loopback route, when its pairing file is there. Says nothing about
    /// whether the loopback is up, which `TunnelProbe` answers.
    static func loopback() -> JitRoute? {
        JitPairingFile.read().map { JitRoute(pairingData: $0, directAddress: nil) }
    }

    /// Posted on the main queue when Direct Connect, its Classic pairing file
    /// or Start for JIT changes.
    static let settingsDidChange = Notification.Name("io.ara.tctish.jit.routeSettingsDidChange")

    /// Turns Direct Connect on or off, lets a direct route that failed be tried
    /// again, and has `Backend` look for JIT again. Main thread. Callers check
    /// for a Classic pairing file before turning it on.
    static func setDirectConnect(_ isOn: Bool) {
        DirectFailure.forget()
        AppSetting.directConnect.set(isOn)
        Log.network.note("direct: Direct Connect \(isOn ? "on" : "off")")
        Backend.conditionsMayHaveChanged()
        NotificationCenter.default.post(name: settingsDidChange, object: nil)
    }

    /// The route JIT could take now, checking that it answers: the direct one
    /// if it can be, else the loopback if it is up. Blocks for up to a couple
    /// of seconds when nothing answers. Not on the main thread.
    static func reachable() -> JitRoute? {
        if let direct = direct() { return direct }
        guard JitPairingFile.exists, TunnelProbe.probeAndReport().isAvailable else { return nil }
        return loopback()
    }

    /// The route to take when the loopback is already known to be up, or
    /// needn't be checked: the direct one if it can be, else the loopback.
    static func current() -> JitRoute? {
        direct() ?? loopback()
    }
}

/// Whether the direct route failed where the loopback might not.
///
/// A Classic pairing file gone stale, or one for another device, passes the
/// check made by `JitRoute.direct()`, which doesn't need a pairing. Remembering
/// the failure lets JIT fall back to the loopback instead of failing the same
/// way every time.
enum DirectFailure {
    private static let lock = NSLock()

    /// The route that failed, or nil.
    private static var failed: JitRoute?

    /// Whether `route` is the one that failed, and the loopback is up to use
    /// instead. Probes the loopback when it is the one that failed, which takes
    /// up to half a second. Not on the main thread.
    static func rules(out route: JitRoute) -> Bool {
        lock.lock()
        let failed = self.failed
        lock.unlock()

        guard let failed, failed.directAddress == route.directAddress,
            failed.pairingData == route.pairingData, JitPairingFile.exists
        else { return false }
        return TunnelProbe.probe().isAvailable
    }

    /// Notes how a helper call over `route` went: a failure when the helper
    /// said it couldn't reach the device, and the end of one when it did.
    ///
    /// No reply at all says nothing about the route, as the helper can be
    /// stopped or time out after attaching, so it changes nothing.
    static func note(_ reply: JITHelper.Reply?, over route: JitRoute) {
        guard route.isDirect, let reply else { return }
        let reachedDevice = reply.ddiMounted != nil || reply.outcome == .succeeded

        lock.lock()
        defer { lock.unlock() }
        if reachedDevice {
            if failed != nil { Log.network.note("direct: reached the device directly again") }
            failed = nil
        } else {
            failed = route
            Log.network.warn("direct: the helper couldn't reach the device directly")
        }
    }

    /// Lets Direct Connect be tried again, after a change that could mend it:
    /// turning it on or off, or a new Classic pairing file.
    static func forget() {
        lock.lock()
        defer { lock.unlock() }
        if failed != nil { Log.network.note("direct: trying Direct Connect again") }
        failed = nil
    }
}
