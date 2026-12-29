//
//  JitEnablement.swift
//  Decides how this launch will run QEMU, and arranges for it.
//
//  Copyright © 2026 Ara Adkins.
//

import Foundation

/// Works out whether this launch can JIT, and does whatever that takes.
///
/// The ordering here is forced and counter-intuitive: QEMU raises its blessing
/// traps **only** if it finds a debugger attached at the moment it allocates
/// its code buffer. The debugger therefore has to be in place _before_ QEMU
/// starts. The helper call that attaches it does not return until QEMU releases
/// the debugger, which cannot happen until QEMU has started.
///
/// So the host issues the call, waits for the *attach* rather than the call,
/// and boots QEMU while the helper is still blocked inside it.
///
/// This all happens off the main thread as `prepareForBoot()` blocks for as
/// long as the attach takes and the window cannot be drawn until the app
/// delegate returns.
enum JitEnablement {

    /// How this launch ended up running.
    enum Outcome {

        /// A debugger attached: QEMU JITs, hands each code region over to be
        /// blessed as it allocates it, and lets the debugger go once the last
        /// one is ready.
        case blessed

        /// Catalyst, which may JIT by entitlement.
        case entitled

        /// No JIT this launch.
        case interpreted(Reason)

        /// Why JIT isn't running.
        enum Reason: Equatable {

            /// The user turned it off.
            case disabledInSettings

            /// A quick action asked for this one launch to run without it.
            case declinedForThisLaunch

            /// No loopback, so no way to reach a debugger.
            case noTunnel

            /// Direct Connect is set up but couldn't reach the device, and
            /// there is no loopback available. Like `tunnelNotAnswering`,
            /// something isn't working.
            case directUnreachable

            /// A tunnel known to be the loopback is up, but the device isn't
            /// answering through it. Unlike `noTunnel`, something set up is not
            /// working, so it is said out loud in both modes.
            case tunnelNotAnswering

            /// Nothing at `JitPairingFile.url`.
            case noPairingFile

            /// The helper never attached within `attachDeadline`.
            case attachTimedOut

            /// A Dynamic mode: the VM starts under TCTI at once, and JIT is
            /// arranged once it is running; see `Backend`.
            case deferred

            var logDescription: String {
                switch self {
                case .disabledInSettings: return "JIT is turned off in settings"
                case .declinedForThisLaunch: return "a quick action asked for a JITless launch"
                case .noTunnel: return "no loopback"
                case .directUnreachable:
                    return "Direct Connect couldn't reach this device, and there's no loopback"
                case .tunnelNotAnswering:
                    return "the loopback is up, but the device didn't answer at "
                        + "\(TunnelProbe.defaultAddress):\(TunnelProbe.defaultPort)"
                case .noPairingFile: return "no pairing file at \(JitPairingFile.url.path)"
                case .attachTimedOut:
                    return String(format: "no debugger attached within %.0fs", attachDeadline)
                case .deferred:
                    return "starting under TCTI; JIT is arranged once the VM is running"
                }
            }

            /// What the status pill says. Has to fit in a capsule, so the
            /// detail stays in `logDescription` where there is room for it.
            var statusMessage: String {
                switch self {
                case .disabledInSettings: return "JIT off in settings"
                case .declinedForThisLaunch: return "JIT off for this launch"
                case .noTunnel: return "No debug tunnel"
                case .directUnreachable: return "Direct Connect unreachable"
                case .tunnelNotAnswering: return "Debug tunnel not answering"
                case .noPairingFile: return "No pairing file"
                case .attachTimedOut: return "Debugger didn't attach"
                case .deferred: return "Starting with TCTI"
                }
            }

            /// The symbol shown beside it.
            var statusSymbol: String {
                switch self {
                case .tunnelNotAnswering, .directUnreachable:
                    // Distinct from the rest on purpose. The others mean JIT isn't set up, which is
                    // ordinary; this one means it is set up and something in the way is broken.
                    return "exclamationmark.triangle.fill"
                default:
                    return "tortoise.fill"
                }
            }
        }

        /// How this outcome reads in the status pill.
        var status: (message: String, symbol: String) {
            switch self {
            case .blessed, .entitled: return ("JIT enabled", "hare.fill")
            case .interpreted(let reason): return (reason.statusMessage, reason.statusSymbol)
            }
        }
    }

    /// What `prepareForBoot()` settled on, or nil while it is still deciding.
    ///
    /// The decision is made on a background queue, so the UI is on screen
    /// before there is an answer.
    private(set) static var outcome: Outcome?

    /// Whether this launch is running with JIT, or nil while it is still being
    /// settled.
    ///
    /// A flattening of `outcome` for callers that only want the one bit of it.
    static var isJitting: Bool? {
        switch outcome {
        case .blessed, .entitled: return true
        case .interpreted: return false
        case nil: return nil
        }
    }

    /// Whether JIT is still being arranged.
    private(set) static var isEnabling = false

    /// Posted on the main queue when either of the two above changes.
    static let stateDidChange = Notification.Name("io.ara.tctish.jit.stateDidChange")

    /// True when a helper is attaching a debugger that QEMU will trap into.
    private(set) static var expectsFreeze = false

    /// What the banner says while JIT is being arranged.
    static let preparingMessage = "Preparing JIT…"

    /// What the blocking banner should say, or nil if it should not be up.
    static var bannerMessage: String? {
        switch outcome {
        case nil: return preparingMessage
        case .blessed: return isEnabling ? preparingMessage : nil
        case .entitled, .interpreted: return nil
        }
    }

    /// How long to wait for the debugger to attach before giving up.
    static let attachDeadline: TimeInterval = 5

    /// How often to look for the debugger while waiting.
    private static let attachPollInterval: TimeInterval = 0.025

    /// Settles how QEMU will run and sets the gates it reads on startup.
    ///
    /// Must be called before `startQemuThread()`, and never on the main thread:
    /// on iOS it blocks for as long as it takes the debugger to attach, up to
    /// `attachDeadline`.
    @discardableResult
    static func prepareForBoot() -> Outcome {
        let outcome = decide()
        publish(outcome)

        // Native code's buffer is handed to a debugger on every iOS device, whichever backend the
        // VM starts on. QEMU reads this when it maps that buffer, which for a VM started under TCTI
        // is at the switch.
        #if targetEnvironment(macCatalyst)
            AppDelegate.blessJitRegions = false
        #else
            AppDelegate.blessJitRegions = true
        #endif

        switch outcome {
        case .blessed:
            AppDelegate.startsNative = true
            Log.jit.note("JIT enabled; QEMU will hand its code buffer to the debugger")

        case .entitled:
            AppDelegate.startsNative = true
            Log.jit.note("JIT enabled by entitlement")

        case .interpreted(let reason):
            AppDelegate.startsNative = false
            Log.jit.note("running under TCTI -- \(reason.logDescription)")
        }

        return outcome
    }

    /// Hands the verdict to the UI.
    private static func publish(_ value: Outcome) {
        DispatchQueue.main.async {
            outcome = value
            NotificationCenter.default.post(name: stateDidChange, object: nil)
        }
    }

    /// Says whether enablement is still running. Same queue, same reason.
    private static func publish(isEnabling value: Bool) {
        DispatchQueue.main.async {
            isEnabling = value
            NotificationCenter.default.post(name: stateDidChange, object: nil)
        }
    }

    // MARK: - The decision

    private static func decide() -> Outcome {
        // A quick action speaks for this launch and this launch only; the setting is left exactly
        // as it was found, and answers for every launch that isn't asked about.
        switch QuickActions.jitRequest {
        case .some(false):
            ExecutionMode.sessionOverride = .never
            return .interpreted(.declinedForThisLaunch)

        case .some(true):
            ExecutionMode.sessionOverride = .always

        case .none:
            if ExecutionMode.current == .never {
                return .interpreted(.disabledInSettings)
            }
        }

        // Always JIT holds the boot for a helper whatever it finds. The Dynamic modes do only when
        // a helper looks reachable -- see `enableWithDebugger` -- and otherwise start under TCTI
        // and leave JIT to `Backend`.
        let waitsForHelper = ExecutionMode.current == .always

        #if targetEnvironment(macCatalyst)
            // Catalyst gets JIT from its entitlements. Nothing to arrange, and nothing to bless.
            return .entitled
        #else
            // Informational only. With or without TXM, iOS 26 will not execute a page this process
            // wrote unless a debugger blessed it, so every device takes the same path. Earlier
            // systems without TXM never needed the blessing, but the attach it comes with is what
            // they did need, and the blessing itself does them no harm.
            Log.jit.note("TXM \(TxmPresence.current.description)")
            return enableWithDebugger(waitsForHelper: waitsForHelper)
        #endif
    }

    /// JIT is only possible with help from another process.
    ///
    /// A debugger having attached is not enough by itself. Without TXM it sets
    /// `CS_DEBUGGED`, which once let the process execute what it wrote, but iOS
    /// 26 refuses that too: a code buffer that no debugger blessed faults on
    /// the first instruction fetched from it, Xcode attached or not. So a
    /// device without TXM goes through the same blessing protocol as one with
    /// it.
    private static func enableWithDebugger(waitsForHelper: Bool) -> Outcome {
        // Already traced, so probably Xcode.
        if jit_debugger_tracing() {
            Log.jit.note("a debugger is already attached; leaving the region to it")
            return .blessed
        }

        // Direct Connect needs no loopback, so it's tried first, and nothing waits on a tunnel for
        // it. Every mode that runs JIT takes it at launch, for the reason given below for a
        // loopback that answers.
        if let direct = JitRoute.direct() {
            needsPairingFile = false
            return attach(route: direct)
        }

        // Before the probe, so a tunnel started for JIT is up for it to find.
        #if TCTISH_TUNNEL
            BundledTunnel.startForJitIfWanted()
        #endif

        guard waitsForHelper else {
            // With a tunnel and a pairing file it takes JIT at launch as Always JIT does: a cold
            // boot under TCTI is slow enough that the seconds the helper takes are paid back many
            // times over. The probe answers within half a second, and at once where there is no
            // tunnel at all.
            let tunnel = TunnelProbe.probeAndReport()

            // Asked for as at launch, so that a JIT that wants only a pairing file can be offered
            // the moment the window exists rather than at the first switch.
            needsPairingFile = wantsPairingFile(tunnel)

            if case .notAnswering = tunnel {
                return .interpreted(.tunnelNotAnswering)
            }

            guard tunnel.isAvailable, let route = JitRoute.loopback() else {
                return .interpreted(.deferred)
            }

            return attach(route: route)
        }

        let tunnel = TunnelProbe.probeAndReport()

        switch tunnel {
        case .available:
            break
        case .notAnswering:
            needsPairingFile = wantsPairingFile(tunnel)
            return .interpreted(.tunnelNotAnswering)
        case .unavailable:
            return .interpreted(JitRoute.isDirectSetUp ? .directUnreachable : .noTunnel)
        }

        guard let route = JitRoute.loopback() else {
            // Direct Connect needs no loopback pairing file, so none is asked for.
            if JitRoute.isDirectSetUp { return .interpreted(.directUnreachable) }

            // Asking for one needs a window, which does not exist yet. The UI picks this up once it
            // has somewhere to put the picker.
            needsPairingFile = true
            return .interpreted(.noPairingFile)
        }

        return attach(route: route)
    }

    /// Whether to offer a pairing file this launch.
    ///
    /// Whenever a loopback is up, answering or not: someone who has gone that
    /// far wants JIT, and will need the file once the loopback works whatever
    /// is wrong with it now. A loopback that doesn't answer counts only if its
    /// tunnel is known to be the loopback (see `TunnelProbeResult`). Without
    /// one there is nothing to suggest they want JIT at all, and the offer
    /// would be noise. Never with Direct Connect set up, which needs no
    /// loopback pairing file.
    private static func wantsPairingFile(_ tunnel: TunnelProbeResult) -> Bool {
        tunnel.loopbackIsUp && !JitPairingFile.exists && !JitRoute.isDirectSetUp
    }

    /// Asks the helper to attach, and waits for it to land.
    private static func attach(route: JitRoute) -> Outcome {
        let started = Date()

        // Set if `enable` comes back having done nothing, which it can do long before the deadline.
        // An unmounted developer disk image is declined in about the time one tunnel handshake
        // takes.
        let declined = Latch()

        // From here until the helper answers, JIT is being arranged. The tail of that is QEMU's
        // code buffer being blessed with every thread in this process stopped. Both flags exist to
        // get something on screen before that happens.
        expectsFreeze = true
        publish(isEnabling: true)

        // `enable` returns only once QEMU has had every region blessed and released the debugger,
        // none of which can happen until QEMU is running, which itself cannot happen until this
        // returns.
        JITHelperClient.enable(route: route, targetPID: getpid()) { reply in
            publish(isEnabling: false)

            guard let reply, reply.outcome == .succeeded else {
                declined.close()

                // Much the commonest reason is an unmounted developer disk image, and fixing that
                // takes a network and minutes. Started now, and JIT comes once it is done; see
                // `prepareInBackground`.
                prepareInBackground(route: route)
                return
            }
        }

        guard waitForDebugger(unless: declined) else {
            // The helper may yet attach after this, and if it does it will wait for a trap that a
            // TCTI boot never raises. Nothing here can call it off; it is logged so that it can be
            // recognized on a device rather than puzzled over.
            return .interpreted(.attachTimedOut)
        }

        Log.jit.note(
            String(
                format: "debugger attached after %.2fs",
                Date().timeIntervalSince(started)))
        return .blessed
    }

    /// Blocks until a debugger attaches, the helper gives up, or time runs out.
    ///
    /// Polls `P_TRACED` and not `CS_DEBUGGED`: the former is exactly what QEMU
    /// tests before trapping, while the latter is sticky and would report an
    /// attach from earlier in this process's life as though it were this one.
    ///
    /// Giving up early matters more than it looks. The first launch on any
    /// device has no developer disk image, so `enable` declines almost at once.
    /// Without this the launch would sit here for the whole deadline waiting
    /// for an attach that is never coming.
    private static func waitForDebugger(unless declined: Latch) -> Bool {
        let clock = ProcessInfo.processInfo
        var deadline = clock.systemUptime + attachDeadline
        var last = clock.systemUptime

        while clock.systemUptime < deadline {
            if jit_debugger_tracing() {
                return true
            }

            if declined.isClosed {
                Log.jit.note("the helper declined, so not waiting out the deadline")
                return false
            }

            Thread.sleep(forTimeInterval: attachPollInterval)

            let now = clock.systemUptime
            let stalled = now - last - attachPollInterval
            last = now

            if stalled > suspensionThreshold {
                deadline += stalled
                Log.jit.note(
                    String(
                        format: "attach wait: suspended for %.1fs; not counting it", stalled))
            }
        }

        return jit_debugger_tracing()
    }

    /// How far past its poll interval a wait has to wake before it counts as
    /// having been suspended. `JITHelperLauncher`'s timeout uses the same rule.
    private static let suspensionThreshold: TimeInterval = 1

    /// Whether `prepareInBackground` is running, from any thread.
    private static var isPreparingDevice = false
    private static let preparingLock = NSLock()

    /// Downloads and mounts the developer disk image.
    ///
    /// Nothing waits on this: by the time it runs the VM is already running
    /// under TCTI. Preparation wants a network and minutes of it, and holding a
    /// launch open for that would be worse than booting slow. Once it is done,
    /// JIT is offered or switched to, as Execution Mode says.
    static func prepareInBackground(route: JitRoute) {
        // One at a time: two would download into the same files.
        preparingLock.lock()
        guard !isPreparingDevice else {
            preparingLock.unlock()
            Log.jit.note("already preparing the device; not starting again")
            return
        }
        isPreparingDevice = true
        preparingLock.unlock()

        Log.jit.note("preparing the device in the background")
        setPreparation(.running(message: "Getting DDI", fraction: nil))

        // In-process, so it can say how it's getting on as it goes. Blocking, hence the queue.
        DispatchQueue.global(qos: .utility).async {
            defer {
                preparingLock.lock()
                isPreparingDevice = false
                preparingLock.unlock()
            }

            // A direct route the helper just failed to get through would only fail again here.
            var route = route
            if route.isDirect, DirectFailure.rules(out: route), let loopback = JitRoute.loopback() {
                route = loopback
            }

            let outcome = DdiPreparation.run(route: route) { message, fraction in
                setPreparation(.running(message: message, fraction: fraction))
            }

            switch outcome {
            case .ready:
                Log.jit.note("device prepared")
                setPreparation(.finished(succeeded: true, message: "JIT is ready"))

                // What JIT was waiting for, so it can be offered or switched to now.
                DispatchQueue.main.async { Backend.conditionsMayHaveChanged() }
            case .failed(let reason):
                Log.jit.note("could not prepare the device -- \(reason)")
                setPreparation(.finished(succeeded: false, message: "Couldn't get DDI"))
            }
        }
    }

    // MARK: - What the UI needs to know

    /// A one-way flag, set on one thread and read on another.
    private final class Latch {
        private let lock = NSLock()
        private var closed = false

        var isClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return closed
        }

        func close() {
            lock.lock()
            defer { lock.unlock() }
            closed = true
        }
    }

    /// Set when JIT was possible but for the want of a pairing file.
    ///
    /// The launch path cannot ask for one -- `UIDocumentPickerViewController`
    /// needs a window, and at this point there isn't one -- so it records the
    /// fact and leaves the asking to whoever has a window.
    private(set) static var needsPairingFile = false

    /// What background preparation is doing, if anything.
    enum Preparation: Equatable {
        case idle

        /// `fraction` is nil only while there is genuinely nothing to measure
        /// -- before the first byte arrives, or when a server declines to say
        /// how big a file is. A bar that can't be drawn is better left undrawn.
        case running(message: String, fraction: Double?)

        case finished(succeeded: Bool, message: String)
    }

    /// Posted on the main queue whenever `preparation` changes.
    static let preparationDidChange = Notification.Name("io.ara.tctish.jit.preparationDidChange")

    private(set) static var preparation: Preparation = .idle

    private static func setPreparation(_ value: Preparation) {
        DispatchQueue.main.async {
            guard preparation != value else { return }
            preparation = value
            NotificationCenter.default.post(name: preparationDidChange, object: nil)
        }
    }

    /// Called once a pairing file has been imported after launch.
    ///
    /// Gets the device ready, after which JIT is offered or switched to; see
    /// `prepareInBackground`.
    static func pairingFileArrived() {
        needsPairingFile = false

        // Off the main thread, as choosing the direct route asks lockdownd.
        DispatchQueue.global(qos: .utility).async {
            guard let route = JitRoute.current() else { return }
            prepareInBackground(route: route)
        }
    }
}
