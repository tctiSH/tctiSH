//
//  BundledTunnel.swift
//  The loopback tunnel bundled with tctiSH.
//
//  Copyright © 2026 Ara Adkins.
//

#if TCTISH_TUNNEL

    import Foundation
    import NetworkExtension

    /// The bundled loopback tunnel's entry in VPN settings: adding and removing
    /// it, turning it on and off, and tracking what it is doing.
    ///
    /// Everything here is read and changed on the main thread, except
    /// `startForJitIfWanted()`.
    enum BundledTunnel {

        /// What the entry in VPN settings is doing.
        enum State: Equatable {

            /// Not read from VPN settings yet.
            case loading

            /// Not in VPN settings.
            case absent

            /// In VPN settings. Unselected when it isn't the VPN iOS turns on;
            /// turning it on selects it.
            case present(status: NEVPNStatus, isSelected: Bool)
        }

        /// Posted on the main queue when `state`, or what `isRunning` says,
        /// changes.
        static let didChange = Notification.Name("io.ara.tctish.bundledTunnel.didChange")

        private(set) static var state: State = .loading

        /// The name VPN settings lists it under. iOS shows the app's name
        /// beneath it.
        static let name = "tctiSH Loopback"

        /// The tunnel interface's address. The same as in the Tunnel extension,
        /// which sets it.
        static let interfaceAddress = "10.7.0.2"

        /// How long the launch, or a shortcut, waits for the tunnel to connect
        /// or disconnect. It connects in well under a second, so this only
        /// bounds a change that went wrong.
        static let startTimeout: TimeInterval = 3

        private static var manager: NETunnelProviderManager?
        private static var observers: [NSObjectProtocol] = []

        /// The completions waiting on the load under way, or nil if none is
        /// under way.
        private static var pendingLoads: [() -> Void]?

        /// Set when a load is asked for while one is under way, which may have
        /// read VPN settings from before the change that asked. That load reads
        /// them again before it finishes.
        private static var needsReload = false

        /// Set while the entry is being added, so a second tap adds nothing.
        private static var isAdding = false

        /// The switch's position from when it is flipped until the status
        /// follows, or nil. Without it, the switch would flick back until then.
        private static var requestedRunning: Bool?

        /// How long `requestedRunning` speaks for the switch at most, in case
        /// the status never follows it.
        private static let requestTimeout: TimeInterval = 5

        /// Counts requests, so a timeout clears only the request it was set
        /// for.
        private static var requestNumber = 0

        private static var providerIdentifier: String {
            (Bundle.main.bundleIdentifier ?? "io.ara.tctiSH") + ".Tunnel"
        }

        /// Whether it is on, or on its way on.
        static var isRunning: Bool {
            if let requestedRunning { return requestedRunning }
            guard case .present(let status, _) = state else { return false }
            return status == .connected || status == .connecting || status == .reasserting
        }

        /// Whether it is connected while Pinned Interface names some other
        /// tunnel, which it then takes the place of: see
        /// `TunnelProbe.probeAndReport()`.
        static var overridesPin: Bool {
            guard isConnected(state), let pinned = TunnelProbe.pinnedInterfaceAddress else {
                return false
            }
            return pinned != interfaceAddress
        }

        /// What it is doing, for the Status row: in the words VPN settings
        /// uses, once it has been read.
        static var summary: String {
            switch state {
            case .loading, .absent:
                return "Checking…"
            case .present(let status, _):
                switch status {
                case .connected: return "Connected"
                case .connecting, .reasserting: return "Connecting…"
                case .disconnecting: return "Disconnecting…"
                default: return "Not Connected"
                }
            }
        }

        // MARK: Reading VPN settings

        /// Reads the entry from VPN settings, as it may have changed there, and
        /// follows it from then on.
        static func load(then completion: (() -> Void)? = nil) {
            follow()

            // One read at a time, with any asked for meanwhile folded into one more: VPN settings
            // changing posts a notification, which loads again.
            if pendingLoads != nil {
                if let completion { pendingLoads?.append(completion) }
                needsReload = true
                return
            }
            pendingLoads = completion.map { [$0] } ?? []
            read()
        }

        /// Reads VPN settings for `load(then:)`, again if asked to meanwhile,
        /// and then calls the completions waiting.
        private static func read() {
            needsReload = false

            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                DispatchQueue.main.async {
                    // A failed read says nothing about the entry, so what was known stands. Taking
                    // it as gone would offer to add a second one.
                    if let error {
                        Log.network.warn(
                            "tunnel: couldn't read VPN settings: \(error.localizedDescription)")
                    } else {
                        adopt(
                            managers?.first {
                                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                                    .providerBundleIdentifier == providerIdentifier
                            })
                    }

                    if needsReload { return read() }

                    let completions = pendingLoads ?? []
                    pendingLoads = nil
                    completions.forEach { $0() }
                }
            }
        }

        /// Starts following the entry: its status, and changes made to it in
        /// VPN settings or Shortcuts while tctiSH is open, as beside Settings
        /// on an iPad.
        private static func follow() {
            guard observers.isEmpty else { return }

            // Every connection of this app's rather than one manager's, so they carry over when the
            // manager is replaced. The app only ever has this one entry.
            observers = [
                NotificationCenter.default.addObserver(
                    forName: .NEVPNStatusDidChange, object: nil, queue: .main
                ) { _ in
                    settleRequest()
                    refresh(announcing: true)
                },
                NotificationCenter.default.addObserver(
                    forName: .NEVPNConfigurationChange, object: nil, queue: .main
                ) { _ in load() },
            ]
        }

        /// Lets the status speak for the switch again once it has moved the way
        /// the switch asked, rather than at the first change: selecting the
        /// entry before starting it can post a change that still reads
        /// disconnected, or invalid. `requestTimeout` covers a status that
        /// never follows.
        private static func settleRequest() {
            guard let requested = requestedRunning else { return }
            guard let status = manager?.connection.status else {
                requestedRunning = nil
                return
            }

            let isGoingOn = status == .connecting || status == .connected || status == .reasserting
            if isGoingOn == requested { requestedRunning = nil }
        }

        /// Sets the switch's position until the status follows it, or until
        /// `requestTimeout`, or clears it with nil.
        private static func request(_ isOn: Bool?) {
            requestedRunning = isOn
            requestNumber += 1
            NotificationCenter.default.post(name: didChange, object: nil)

            guard isOn != nil else { return }
            let number = requestNumber
            DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout) {
                guard requestNumber == number, requestedRunning != nil else { return }
                request(nil)
            }
        }

        private static func adopt(_ found: NETunnelProviderManager?) {
            manager = found
            if found == nil { requestedRunning = nil }
            refresh()
        }

        /// Reads the state from the manager, and posts `didChange` if it
        /// changed or `announcing` says to.
        private static func refresh(announcing: Bool = false) {
            let current: State
            if let manager {
                current = .present(status: manager.connection.status, isSelected: manager.isEnabled)
            } else {
                current = .absent
            }

            let previous = state
            guard current != previous || announcing else { return }
            state = current
            NotificationCenter.default.post(name: didChange, object: nil)

            // Turned on while tctiSH is open, so JIT may be possible now. Not on the first read,
            // which finds it as it already was.
            if previous != .loading, !isConnected(previous), isConnected(current) {
                Backend.conditionsMayHaveChanged()
            }
        }

        private static func isConnected(_ state: State) -> Bool {
            if case .present(.connected, _) = state { return true }
            return false
        }

        // MARK: Changing VPN settings

        /// Adds the entry to VPN settings, which asks the user first.
        ///
        /// Unselected, so that adding it leaves alone whatever VPN is selected,
        /// and on. Turning it on selects it.
        static func add(completion: @escaping (Error?) -> Void) {
            guard manager == nil, !isAdding else { return completion(nil) }
            isAdding = true

            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerIdentifier
            configuration.serverAddress = TunnelProbe.defaultAddress

            let added = NETunnelProviderManager()
            added.protocolConfiguration = configuration
            added.localizedDescription = name
            added.isEnabled = false

            save(added) { error in
                isAdding = false
                if error == nil { Log.network.note("tunnel: added to VPN settings") }
                completion(error)
            }
        }

        /// Takes the entry out of VPN settings, which also turns it off.
        static func remove(completion: @escaping (Error?) -> Void) {
            guard let manager else { return completion(nil) }

            manager.removeFromPreferences { error in
                DispatchQueue.main.async {
                    if error == nil {
                        Log.network.note("tunnel: removed from VPN settings")
                        adopt(nil)
                    }
                    completion(error)
                }
            }
        }

        /// Turns the tunnel on or off. Turning it on selects it first if it
        /// isn't selected.
        static func setRunning(_ isOn: Bool, completion: @escaping (Error?) -> Void) {
            guard let manager else { return completion(nil) }

            request(isOn)

            func finish(_ error: Error?) {
                if error != nil { request(nil) }
                completion(error)
            }

            guard isOn else {
                manager.connection.stopVPNTunnel()
                return finish(nil)
            }

            func start() {
                do {
                    try manager.connection.startVPNTunnel()
                    finish(nil)
                } catch {
                    finish(error)
                }
            }

            if manager.isEnabled {
                start()
            } else {
                manager.isEnabled = true
                save(manager) { error in
                    if let error { return finish(error) }
                    start()
                }
            }
        }

        /// Saves a changed entry and loads it again, as a newly saved entry
        /// can't be started until it has been reloaded. A failed save is undone
        /// by reading VPN settings again.
        private static func save(
            _ changed: NETunnelProviderManager, completion: @escaping (Error?) -> Void
        ) {
            changed.saveToPreferences { error in
                if let error {
                    return DispatchQueue.main.async {
                        load()
                        completion(error)
                    }
                }

                changed.loadFromPreferences { error in
                    DispatchQueue.main.async {
                        adopt(changed)
                        completion(error)
                    }
                }
            }
        }

        // MARK: Starting for JIT

        /// Starts the tunnel when Start for JIT is on, it's in VPN settings and
        /// it isn't already on, and waits up to `startTimeout` for it to
        /// connect.
        ///
        /// Blocks, so never call it on the main thread. Called at launch,
        /// before JIT probes for a loopback.
        static func startForJitIfWanted() {
            guard AppSetting.tunnelStartsForJit.bool else { return }

            let started = DispatchTime.now()
            let settled = DispatchSemaphore(value: 0)
            let wait = StartWait()

            DispatchQueue.main.async {
                load {
                    guard case .present(let status, _) = state, status != .connected else {
                        settled.signal()
                        return
                    }

                    // VPN settings answered after the launch stopped waiting. Started all the same:
                    // once it connects, the VM switches to JIT as for a tunnel turned on by hand.
                    guard !wait.isOver else {
                        guard status == .disconnected || status == .invalid else { return }
                        Log.network.note("tunnel: starting for JIT, late")
                        setRunning(true) { _ in }
                        return
                    }

                    wait.observer = NotificationCenter.default.addObserver(
                        forName: .NEVPNStatusDidChange, object: nil, queue: .main
                    ) { _ in
                        // Disconnected or invalid counts as a failure only once connecting has
                        // begun: selecting the entry before starting it can post a change that
                        // still reads either.
                        switch manager?.connection.status {
                        case .connecting, .reasserting:
                            wait.hasBegun = true
                        case .connected:
                            let nanoseconds =
                                DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
                            Log.network.note(
                                String(
                                    format: "tunnel: connected after %.1fms",
                                    Double(nanoseconds) / 1e6))
                            settled.signal()
                        case .disconnected where wait.hasBegun, .invalid where wait.hasBegun, nil:
                            Log.network.warn("tunnel: didn't connect")
                            settled.signal()
                        default:
                            break
                        }
                    }

                    // Already on its way, as when it was turned on just before tctiSH launched.
                    if status == .connecting || status == .reasserting {
                        wait.hasBegun = true
                        return
                    }

                    Log.network.note("tunnel: starting for JIT")
                    setRunning(true) { error in
                        guard let error else { return }
                        Log.network.warn(
                            "tunnel: couldn't start for JIT: \(error.localizedDescription)")
                        settled.signal()
                    }
                }
            }

            if settled.wait(timeout: .now() + startTimeout) == .timedOut {
                Log.network.warn("tunnel: not connected after \(Int(startTimeout * 1000))ms")
            }
            DispatchQueue.main.async {
                wait.isOver = true
                if let observer = wait.observer {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }

        /// One wait in `startForJitIfWanted()`, kept on the main thread:
        /// whether it is over, so a late answer from VPN settings starts
        /// nothing, whether the tunnel has begun connecting, and the observer
        /// to remove once it is over.
        private final class StartWait {
            var isOver = false
            var hasBegun = false
            var observer: NSObjectProtocol?
        }
    }

    /// A description of a problem with the bundled tunnel.
    enum BundledTunnelProblem: Error {
        case unreadable
        case didNotConnect
    }

    /// The tunnel's reads and changes as async calls, for use from the
    /// Shortcuts actions. Main thread, like the rest of `BundledTunnel`.
    @MainActor
    extension BundledTunnel {

        /// How long a just-read status is given to change before it is
        /// believed.
        private static let statusSettleTime: TimeInterval = 0.5

        /// Turns Start for JIT on or off. Main thread.
        static func setStartsForJit(_ isOn: Bool) {
            AppSetting.tunnelStartsForJit.set(isOn)
            NotificationCenter.default.post(name: JitRoute.settingsDidChange, object: nil)
        }

        /// Whether `status` is the tunnel on, or on its way on.
        static func isRunning(_ status: NEVPNStatus) -> Bool {
            status == .connected || status == .connecting || status == .reasserting
        }

        /// Reads VPN settings and returns the entry's status, or nil if it
        /// isn't there. Throws `unreadable` if VPN settings couldn't be read.
        ///
        /// A just-read entry can report itself disconnected, or invalid, until
        /// its first status change arrives, even with the tunnel up. So such a
        /// reading is given `statusSettleTime` to change, which costs that much
        /// only when the tunnel really is off.
        static func loadSettled() async throws -> NEVPNStatus? {
            await withCheckedContinuation { continuation in
                load { continuation.resume() }
            }
            guard state != .loading else { throw BundledTunnelProblem.unreadable }

            guard let status = manager?.connection.status else { return nil }
            if status == .disconnected || status == .invalid {
                _ = await NotificationCenter.default.next(
                    .NEVPNStatusDidChange, within: statusSettleTime)
            }
            return manager?.connection.status
        }

        /// `setRunning(_:completion:)`, waited on.
        static func setRunning(_ isOn: Bool) async throws {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                setRunning(isOn) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        }

        /// Waits up to `startTimeout` for the tunnel to be on, or off, and
        /// returns which it is. Throws `didNotConnect` if it began connecting
        /// and then fell back.
        ///
        /// By status changes, as `startForJitIfWanted()` waits. A disconnected
        /// reading after connecting began is given `statusSettleTime` to turn
        /// out stale, as one can be when VPN settings are read again meanwhile.
        static func waitUntil(running isOn: Bool) async throws -> Bool {
            let deadline = Date().addingTimeInterval(startTimeout)
            var began = false

            while true {
                guard let status = manager?.connection.status else { return false }
                switch status {
                case .connected:
                    if isOn { return true }
                case .connecting, .reasserting:
                    began = true
                case .disconnected, .invalid:
                    if !isOn { return false }
                    if began {
                        let changed = await NotificationCenter.default.next(
                            .NEVPNStatusDidChange, within: statusSettleTime)
                        if changed { continue }
                        throw BundledTunnelProblem.didNotConnect
                    }
                default:
                    break
                }

                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0,
                    await NotificationCenter.default.next(
                        .NEVPNStatusDidChange, within: remaining)
                else {
                    // Out of time: says where it actually is, not where it was asked to go.
                    return manager?.connection.status == .connected
                }
            }
        }
    }

#endif
