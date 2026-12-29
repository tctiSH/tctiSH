//
//  AppDelegate.swift
//  Primary application OS-event handlers.
//
//  Copyright (c) 2022 Katherine Temkin <k@ktemkin.com>
//

import UIKit
import AVKit
import Atomics

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {
    var qemu: QEMUInterface?
    var configServer: ConfigServer?
    var saving: Bool = false {
        didSet { QEMUInterface.machineAway.store(machineIsAway, ordering: .relaxed) }
    }

    /// The snapshot the machine is parked on, while parked: stopped, saved, and
    /// its RAM given back to iOS. Main thread only.
    ///
    /// See `handleEnteredBackground` and `unpark`.
    private var parkedTag: String? {
        didSet { QEMUInterface.machineAway.store(machineIsAway, ordering: .relaxed) }
    }

    /// Whether an `unpark` is running. Main thread only.
    private var unparking = false {
        didSet { QEMUInterface.machineAway.store(machineIsAway, ordering: .relaxed) }
    }

    /// Whether the code cache was handed back while parked, and has to be
    /// prepared again before the machine may run. Main thread only.
    private var codeCacheNeedsPreparing = false

    /// Whether the app is in the background.
    ///
    /// Atomic because the save reads it from its thread at the moment it
    /// decides whether to park: someone who came back while the snapshot was
    /// being written doesn't want the machine parked under them.
    private let away = ManagedAtomic<Bool>(false)

    /// Where the slow half of the launch runs.
    ///
    /// Serialized because the debugger has to be attached _before_ QEMU
    /// allocates its code buffer so that JIT enablement can happen. We enforce
    /// this using a serial queue without any locking.
    private let bootQueue = DispatchQueue(label: "io.ara.tctiSH.boot")

    /// The controller used to support Picture in Picture.
    var pipController: AVPictureInPictureController?

    // Global application state.
    // FIXME: move these to a nice, clean singleton
    static var forceRecoveryBoot = false

    /// Whether QEMU starts on native code rather than TCTI. It can be switched
    /// while it runs; see `Backend`.
    static var startsNative = false

    /// Whether QEMU should hand native code's buffer to an attached debugger.
    ///
    /// True on every iOS device, TXM or not, and whichever backend the VM
    /// starts on. The helper forces StikJIT's script on to match, as the two
    /// must never disagree.
    static var blessJitRegions = false
    static var isFirstBoot = false
    static var memoryValueChanged = false

    /// Whether the code cache size has moved since the last boot.
    ///
    /// Separate from `memoryValueChanged` because guest RAM is part of the
    /// migration stream, so changing it invalidates every snapshot and forces a
    /// cold boot. The code cache is never migrated at all, so a change here
    /// waits for a restart but never costs the session.
    static var codeCacheChanged = false

    /// Whether the machine this build makes differs from the one the last
    /// snapshot was taken of.
    ///
    /// Covers all three of QEMU's migration version, the machine's shape, and
    /// the bundled kernel and initramfs (see `VmSnapshots`). Any of them moving
    /// means the saved session describes a machine we can no longer build, so
    /// it is discarded rather than half-restored.
    static var snapshotEpochChanged = false

    /// When `didFinishLaunchingWithOptions` began.
    ///
    /// The launch screen stays up until the first frame is drawn, so every
    /// synchronous thing the launch path does is time the user spends looking
    /// at nothing.
    static var launchStarted = Date()

    /// How long since the launch began, for the log.
    static func sinceLaunch() -> String {
        String(format: "%.2fs", Date().timeIntervalSince(launchStarted))
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        AppDelegate.launchStarted = Date()

        // First, so that nothing this launch logs, and nothing QEMU prints, is missed. A debugger
        // this early is Xcode's, and its console is reading stderr.
        LogFile.start(captureStderr: !jit_debugger_tracing())

        // Has to happen before launching finishes, and costs nothing if pairing is never used.
        PairingKeepAlive.register()

        let default_images: [String: [String: String]] = [:]

        // Register our default values; which will be used for any unset values.
        UserDefaults.standard.register(defaults: [
            "resume_behavior": "persistent_boot",
            "boot_snapshot": "",
            "disk_name": "disk",
            "font_size": 14,
            "terminal_ligatures": true,
            "dark_terminal_theme": TerminalThemes.Appearance.dark.defaultID,
            "light_terminal_theme": TerminalThemes.Appearance.light.defaultID,
            "attempting_boot": false,
            "jit_mode": ExecutionMode.dynamicAuto.rawValue,
            "flush_jit_buffers": false,
            "loopback_pinned": false,
            "loopback_pinned_address": "",
            "tunnel_starts_for_jit": false,
            "direct_connect": false,
            "rcg": true,
            "images": default_images,
            "memory": "1G",
            "code_cache_mode": CodeCache.defaultMode.rawValue,
            "code_cache_ceiling": CodeCache.autoCeiling,
            "code_cache_notifications": true,
            "keep_running_in_background": false,
            "keep_running_indefinitely": false,
            "park_in_background": false,
            "release_code_cache_in_background": false,
            "file_cache_budget": GuestPreparation.defaultFileCacheBudget,
            "shared_folder_write_back": true,
            "pinned_keys": BarKey.defaultPinned.map(\.rawValue),
            "hide_key_bar_with_hardware_keyboard": false,
            "send_shortcuts_to_linux": false,
            "arrow_repeat_delay": ArrowRepeat.defaultDelay,
            "allow_clipboard_read": false,
            "allow_shortcut_actions": true,
            "scrollback": TTY.defaultScrollback,
            "step_through_system_ttys": false,
            "show_kernel_log": false,
            "show_vm_management": false,
            "keep_programs_when_closing_window": true,
            "default_command": "",
        ])

        // Before anything reads it.
        ExecutionMode.migrate()

        // RCG was off by default before, and a failed boot turned it off, so a stored off may not
        // be the user's choice. Every install starts from the new default once.
        if !UserDefaults.standard.bool(forKey: "rcg_default_on") {
            UserDefaults.standard.removeObject(forKey: AppSetting.rcg.rawValue)
            UserDefaults.standard.set(true, forKey: "rcg_default_on")
        }

        // If we attempted a boot, but did not finish one, something went wrong last time. Force a
        // recovery boot.
        if UserDefaults.standard.bool(forKey: "attempting_boot") {
            AppDelegate.forceRecoveryBoot = true
        }

        // Under the scene life cycle the item usually comes with the scene instead, which
        // `handleSceneWillConnect` picks up.
        if let item = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem {
            QuickActions.adopt(item)
        }

        // Create a QEMU interface, which will launch our background kernel.
        qemu = QEMUInterface()

        // All of these are cheap, and all have to be read before the boot records this launch's
        // values over the top of them.
        AppDelegate.memoryValueChanged = qemu!.memoryValueChanged()
        AppDelegate.codeCacheChanged = CodeCache.changedSinceLastBoot
        AppDelegate.snapshotEpochChanged = VmSnapshots.changedSinceLastBoot
        AppDelegate.isFirstBoot = qemu!.isFirstBoot()

        // Connects to its port once QEMU is listening, whether or not the VM is up yet, so it lives
        // here, where the scene callbacks can rely on finding it.
        configServer = ConfigServer(qemuInterface: qemu!)

        // The app's background and foreground: UIKit posts these as the last window leaves and the
        // first comes back, so a window that is minimized while another is in use doesn't save or
        // park the machine. Coming back is also when windows closed meanwhile without a word from
        // the OS are found.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleEnteredBackground()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            WindowScenes.closeUnshown()
            self?.handleWillEnterForeground()
        }

        // A window that closes takes its scene session with it.
        NotificationCenter.default.addObserver(
            forName: TTYs.windowDidClose, object: nil, queue: .main
        ) { notification in
            guard let window = notification.object as? TTYWindow else { return }
            WindowScenes.destroySession(of: window)
        }
        // The menu bar lists the windows, so it rebuilds as their number changes.
        MenuBar.watchWindows()
        MenuBar.watchThemes()

        // Settings First holds the boot until settings is closed.
        NotificationCenter.default.addObserver(
            forName: SettingsViewController.didClose, object: nil, queue: .main
        ) { [weak self] _ in
            self?.releaseBootHeldForSettings()
        }

        // Nothing slow left above, so this is the point at which UIKit is free to draw.
        Log.ui.note("launch: delegate returned at \(AppDelegate.sinceLaunch())")

        return true
    }

    /// Whether the boot has been asked for. Main thread only.
    private var bootRequested = false

    /// Whether the boot waits for settings to be closed: the Settings First
    /// quick action, for changing something before Linux starts rather than
    /// after. Main thread only.
    static var bootHeldForSettings = false

    /// Lets the held boot go, once settings are closed.
    ///
    /// What the launch read ahead of the boot is read again first, as settings
    /// may have changed it: the disk, which `QEMUInterface` fixes when it is
    /// made, and whether memory, the code cache or the machine changed since
    /// the last boot, which decide what the terminal says.
    private func releaseBootHeldForSettings() {
        guard Self.bootHeldForSettings else { return }
        Self.bootHeldForSettings = false

        let qemu = QEMUInterface()
        self.qemu = qemu
        configServer?.qemu = qemu
        AppDelegate.memoryValueChanged = qemu.memoryValueChanged()
        AppDelegate.codeCacheChanged = CodeCache.changedSinceLastBoot
        AppDelegate.snapshotEpochChanged = VmSnapshots.changedSinceLastBoot
        AppDelegate.isFirstBoot = qemu.isFirstBoot()

        Log.ui.note("settings first: settings closed; booting")
        AppStatus.shared.showBootMessage()
        beginBoot()
    }

    /// The menu bar, which `MenuBar` fills in. It lists tctiSH's commands and
    /// their shortcuts, in the ⌘-hold overlay as well, and they work whatever
    /// has focus. iPhone, with no menu bar, gets the same shortcuts from
    /// `ViewController.keyCommands`.
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        MenuBar.build(with: builder)
    }

    /// Takes whatever the scene brought with it.
    ///
    /// A quick action does not arrive until the scene connects, and two of the
    /// three mean nothing to a process that has already allocated QEMU's code
    /// buffer, so it has to be in hand before the boot. The boot itself waits a
    /// step longer, for the scene to come to the foreground; see `beginBoot`.
    ///
    /// Called by `SceneDelegate`, which is where UIKit delivers this.
    func handleSceneWillConnect(shortcutItem: UIApplicationShortcutItem?) {
        guard let shortcutItem else { return }
        handleQuickAction(shortcutItem)
    }

    /// A quick action from either of UIKit's two doors, settled by whether the
    /// boot has started rather than by which door it came through.
    func handleQuickAction(_ shortcutItem: UIApplicationShortcutItem) {
        if bootRequested {
            QuickActions.performWhileRunning(shortcutItem)
        } else {
            QuickActions.adopt(shortcutItem)
        }
    }

    /// Starts the boot if nothing has yet. Called by `SceneDelegate` from
    /// `sceneDidBecomeActive`, as a backstop: `handleWillEnterForeground`
    /// starts it first, and this is here in case UIKit ever skips that on a
    /// launch, which would otherwise leave the app with no machine at all.
    func handleSceneInForeground() {
        beginBoot()
    }

    /// Settles how we're going to run, arranges it, and boots.
    private func beginBoot() {
        guard !bootRequested, !Self.bootHeldForSettings else { return }
        bootRequested = true

        // Mark ourselves as attempting a boot. Here rather than at launch, so that a background
        // launch iOS kills before the user ever opens the app is not mistaken for a failed boot,
        // which would force a recovery boot and throw away the saved session.
        UserDefaults.standard.set(true, forKey: "attempting_boot")

        bootQueue.async { [weak self] in
            let outcome = JitEnablement.prepareForBoot()
            Log.ui.note("launch: jit settled at \(AppDelegate.sinceLaunch())")

            // QEMU's first act with a debugger attached is to trap for its code buffer, and that
            // trap stops every thread here until the last page is blessed.
            if case .blessed = outcome, JitEnablement.expectsFreeze {
                FreezeBanner.raiseAndWait(JitEnablement.preparingMessage)
            }

            self?.bootQemu()
            Log.ui.note("launch: qemu started at \(AppDelegate.sinceLaunch())")

            DispatchQueue.main.async {
                Backend.booted()
                AppDelegate.qemuStarted = true
                NotificationCenter.default.post(name: AppDelegate.qemuDidStart, object: nil)
            }
        }
    }

    /// Starts the VM. Runs on `bootQueue`, after JIT has been settled.
    func bootQemu() {
        qemu!.startQemuThread(forceRecoveryBoot: AppDelegate.forceRecoveryBoot)
    }

    /// Called as windows are closed while tctiSH is in front, from App Exposé
    /// or the window controls. iOS reports windows closed at other times only
    /// sometimes; `WindowScenes.closeUnshown` catches the rest.
    func application(
        _ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>
    ) {
        for session in sceneSessions {
            Log.ui.note("windows: \(session.persistentIdentifier) was closed")
            TTYs.shared.windowDiscarded(session: session.persistentIdentifier)
        }
    }

    /// Saves VM state as the app leaves the foreground, once no window is left
    /// foregrounded. With Keep Running on, the machine carries on after the
    /// save instead of parking; see `KeepRunning`.
    func handleEnteredBackground() {
        // Going back to the background cancels a wait for the save to finish. There is no
        // foreground left to tell, and `handleWillEnterForeground` will wait again.
        returnedMidSave = false
        away.store(true, ordering: .relaxed)
        Vcpus.enteredBackground()
        GuestPreparation.stopTrimmingWhileIdle()

        // iOS accepts the Keep Running task only while the app still counts as in front, which it
        // does as the app enters the background. A save running meanwhile sees the task and doesn't
        // park.
        let keepingRunning =
            Self.qemuStarted && parkedTag == nil && KeepRunning.shared.enteredBackground()

        // A save still running from an earlier time away asks for background time again: what it
        // had has most likely run out, and without more the OS will suspend it very quickly.
        if saving {
            holdForRunningSave()
            return
        }

        // An unpark in flight saves again when it finishes, seeing that we are away; a parked
        // machine is already saved, and there is nothing running to save.
        if unparking || parkedTag != nil {
            return
        }

        if backgroundToPip() {
            Log.ui.note("switched to picture in picture")
            return ();
        }

        // The save when leaving always triggers, even if the VM stays running.
        saveOnLeaving()
        Log.ui.note(keepingRunning ? "backgrounded; keeping the machine running" : "backgrounded")
    }

    /// Saves the session for the time away, and parks the machine afterwards if
    /// Release Memory says to and nothing keeps it running. Main thread.
    private func saveOnLeaving() {
        // Never snapshot a machine that Linux isn't known to be up on, as the invalid snapshot
        // could replace a valid one. Main thread, where the agent updates it.
        guard GuestAgent.shared.isUp else {
            Log.ui.note("backgrounded before Linux was up; not saving")
            return
        }

        let application = UIApplication.shared

        saving = true
        saveRoundStarted = Date()

        // Off the main thread, with the assertion held until the save is really finished.
        //
        // Snapshotting a multi-gigabyte guest takes far longer than the moment iOS gives an app on
        // its way out, so it has to run under a background task, and it cannot run *on* the main
        // thread, because the expiration handler that gives the assertion back is called there.
        var task = UIBackgroundTaskIdentifier.invalid

        // Giving the assertion back and finishing the save are separate events, and conflating them
        // lets a second save start on top of the first. Expiry means "hand this back now or be
        // killed" but it does not stop the work, which carries on until its deadlines run out.
        // `saving` therefore stays true until the work actually ends.
        let releaseAssertion = {
            guard task != .invalid else { return }

            application.endBackgroundTask(task)
            task = .invalid
        }

        task = application.beginBackgroundTask(withName: "Saving Linux state") { [weak self] in
            // Not `reportSaveFailure`: expiry means "hand the assertion back", not "the save
            // failed". The work carries on and often finishes, so the announcement is deferred and
            // withdrawn if it does.
            if let self, let started = saveRoundStarted {
                qemu?.reportSaveRanOutOfTime(unlessSavedSince: started)
            }
            releaseAssertion()
        }

        // Read here rather than on the save's thread, so that a change made while a save is running
        // takes effect at the next one rather than halfway through this one. The code cache only
        // ever goes with the machine's memory: a machine that isn't parked is still running on it.
        // With Keep Running on too, `save` starts the machine again instead of parking it.
        let parking = AppSetting.parkInBackground.bool
        let releasingCode = parking && AppSetting.releaseCodeCacheInBackground.bool
        let fileCacheBudget = AppSetting.fileCacheBudget.integer

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Before the save, so that the guest's dirty data is on the disk the snapshot holds,
            // and the cache it drops isn't in the snapshot at all.
            GuestPreparation.prepareForSave(fileCacheBudget: fileCacheBudget) {
                self?.away.load(ordering: .relaxed) ?? false
            }

            let parked = self?.save(thenPark: parking, releasingCode: releasingCode)

            DispatchQueue.main.async {
                releaseAssertion()
                self?.saveDidFinish(
                    parkedOn: parked?.tag, codeReleased: parked?.codeReleased ?? false)
            }
        }
    }

    /// Keep Running's task ended while the app is away. The session is saved
    /// again and parked if configured to, behaving like leaving with Keep
    /// Running off. A save still running from leaving parks at its end instead,
    /// as it decides at the last moment. Main thread.
    func keepRunningEnded() {
        guard away.load(ordering: .relaxed) else { return }

        // The task's background time is going, so the save needs its own.
        if saving {
            Log.ui.note("keep running: ended while away, mid-save")
            holdForRunningSave()
            return
        }
        guard !unparking, parkedTag == nil else { return }

        Log.ui.note("keep running: ended while away; saving again")
        saveOnLeaving()
    }

    /// Saves the session and, if asked and still away, parks the machine, and
    /// then hands its code cache back too if asked.
    ///
    /// Returns what it is parked on, or nil if it is running. Off the main
    /// thread.
    private func save(thenPark parking: Bool, releasingCode: Bool) -> (
        tag: String, codeReleased: Bool
    )? {
        guard let qemu else { return nil }

        guard case .savedAndStopped(let tag) = qemu.performBackgroundSave(leavingStopped: parking)
        else {
            return nil
        }

        // Decided at the last moment. Coming back mid-save means someone is waiting for the
        // terminal, and parking would only make them wait for a load as well. Keep Running, started
        // or still going, means the machine is to carry on.
        guard away.load(ordering: .relaxed), !KeepRunning.shared.isKeepingRunning else {
            qemu.continueStopped()
            return nil
        }

        // Running again if it didn't park; see `park`.
        guard qemu.park() else { return nil }

        Log.qemu.note("park: parked on '\(tag)'")

        // Only now, with the machine parked: nothing can run into the cache until it has been
        // prepared again.
        let codeReleased = releasingCode && CodeCacheMonitor.releaseWhileParked()

        // On TCTI, native code's buffer is idle and goes whenever Flush JIT Buffers says it should.
        Backend.releaseNativeNow()
        return (tag, codeReleased)
    }

    /// Picks up where the app left off after a spell in the background.
    ///
    /// The terminal needs nothing: its programs belong to the console, and kept
    /// running for as long as the machine did. A parked machine is brought
    /// back, though, and a save still running holds the machine stopped, so the
    /// terminal doesn't answer until it finishes, which is said rather than
    /// left to look like a hang.
    func handleWillEnterForeground() {
        // The first time, this is the launch: what follows then finds no machine and nothing to do.
        beginBoot()

        away.store(false, ordering: .relaxed)
        KeepRunning.shared.willEnterForeground()
        Vcpus.willEnterForeground()
        GuestPreparation.startTrimmingWhileIdle()

        if parkedTag == nil {
            Backend.conditionsMayHaveChanged()
        }

        // A parked machine has to be brought back, or it stays parked for good.
        if let tag = parkedTag {
            unpark(tag: tag)
            return
        }

        if saving, !unparking {
            Log.ui.note("returned to the foreground mid-save; the terminal waits for it")

            returnedMidSave = true
            NotificationCenter.default.post(name: AppDelegate.returnedDuringSave, object: nil)

            // Someone is watching the save now, so the alert queued at expiry isn't needed: a save
            // that then fails says so in the app.
            qemu?.withdrawSaveFailureAlert()
            return
        }

        // Nothing to wait for. A save or an unpark that the app came back during, and then left
        // again before it finished, has finished since with nobody here to take its pill down. Only
        // once Linux is up, so that this never takes down the pill for a boot.
        if !saving, !unparking, GuestAgent.shared.isUp {
            NotificationCenter.default.post(name: AppDelegate.machineIsBack, object: nil)
        }
    }

    /// Whether the app came back while a save was running, and is waiting for
    /// it to finish.
    private var returnedMidSave = false

    /// When the running save's round began: the app leaving, before the guest's
    /// preparation. Each expiry asks whether a save has worked since, as the
    /// park that follows a save can run past the background time, and a save
    /// that worked needs no alert. Main thread.
    private var saveRoundStarted: Date?

    /// The background time asked for when the app leaves again while a save is
    /// still running, held until the save finishes. Main thread.
    private var runningSaveHold = UIBackgroundTaskIdentifier.invalid

    /// Asks for background time for a save still running as the app leaves
    /// again. Its expiry queues the "Session not saved" alert, as the first
    /// expiry did, since coming back in between took that one down.
    private func holdForRunningSave() {
        guard runningSaveHold == .invalid else { return }
        runningSaveHold = UIApplication.shared.beginBackgroundTask(
            withName: "Finishing Linux save"
        ) { [weak self] in
            if let self, let started = saveRoundStarted {
                qemu?.reportSaveRanOutOfTime(unlessSavedSince: started)
            }
            self?.releaseRunningSaveHold()
        }
    }

    /// Gives back the background time `holdForRunningSave` asked for, if any.
    /// Main thread.
    private func releaseRunningSaveHold() {
        guard runningSaveHold != .invalid else { return }
        UIApplication.shared.endBackgroundTask(runningSaveHold)
        runningSaveHold = .invalid
    }

    /// Whether the machine is being saved, is parked, or is coming back from a
    /// park, any of which a switch of backend must wait out. Main thread.
    var machineIsAway: Bool {
        saving || parkedTag != nil || unparking
    }

    /// Posted on the main queue when the app comes back while the session is
    /// being saved, which holds the machine stopped until it is done.
    static let returnedDuringSave = Notification.Name("io.ara.tctish.returnedDuringSave")

    /// Posted on the main queue once QEMU has been started, and so is about to
    /// listen on its sockets.
    static let qemuDidStart = Notification.Name("io.ara.tctish.qemuDidStart")

    /// Whether QEMU has been started. Main thread.
    private(set) static var qemuStarted = false

    /// Posted on the main queue when the machine is running again after the app
    /// came back to it: a save it came back during has finished, or a parked
    /// machine has been brought back.
    static let machineIsBack = Notification.Name("io.ara.tctish.machineIsBack")

    /// Marks a save finished, and does whatever was waiting on it.
    private func saveDidFinish(parkedOn tag: String? = nil, codeReleased: Bool = false) {
        saving = false
        releaseRunningSaveHold()
        parkedTag = tag
        codeCacheNeedsPreparing = codeReleased

        // Still running, so its vCPUs can follow the app.
        Vcpus.machineMayHaveChanged()

        // Parked just as someone came back. `handleWillEnterForeground` saw a save running and left
        // it to us; a parked machine in the foreground has to come back.
        if let tag, !away.load(ordering: .relaxed) {
            returnedMidSave = false
            unpark(tag: tag)
            return
        }

        guard returnedMidSave else { return }
        returnedMidSave = false

        Log.ui.note("session save finished; the machine is running again")
        NotificationCenter.default.post(name: AppDelegate.machineIsBack, object: nil)
    }

    /// Brings a parked machine back.
    ///
    /// Main thread. The load itself runs off it, because it reads the whole
    /// session back from storage, and the boot pill says what is going on.
    private func unpark(tag: String) {
        guard let qemu, !unparking else { return }

        unparking = true
        NotificationCenter.default.post(name: AppDelegate.unparkStarted, object: nil)
        Log.ui.note("returned to the foreground parked; unparking '\(tag)'")

        // The code cache first, if it went while parked: the machine must not run a single
        // instruction before it is prepared, and where blessing applies this is the freeze.
        prepareCodeCacheIfNeeded { [weak self] prepared in
            guard prepared else {
                self?.unparkDidFinish(unparked: false)
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let unparked = qemu.unpark(tag: tag)

                DispatchQueue.main.async {
                    self?.unparkDidFinish(unparked: unparked)
                }
            }
        }
    }

    /// Prepares a code cache that was handed back while parked, as at launch,
    /// and says whether the machine may now run. Main thread.
    private func prepareCodeCacheIfNeeded(then proceed: @escaping (Bool) -> Void) {
        guard codeCacheNeedsPreparing else {
            proceed(true)
            return
        }

        CodeCacheMonitor.prepareAfterPark { [weak self] prepared in
            if prepared {
                self?.codeCacheNeedsPreparing = false
            }
            proceed(prepared)
        }
    }

    /// Posted on the main queue when a parked machine starts coming back.
    static let unparkStarted = Notification.Name("io.ara.tctish.unparkStarted")

    /// Posted on the main queue when a parked machine couldn't be brought back,
    /// and is waiting for `recoverFromFailedUnpark`.
    static let unparkDidFail = Notification.Name("io.ara.tctish.unparkDidFail")

    /// The ways on from a parked machine that wouldn't come back.
    enum UnparkRecovery {
        case retry

        /// Quit, so that the next launch resumes from the snapshot on disk.
        case quit

        /// A cold boot. The session is lost.
        case startAfresh
    }

    /// Acts on the answer to `unparkDidFail`, and returns whether it did: not
    /// if the machine has meanwhile come back, or is on its way. Main thread.
    @discardableResult
    func recoverFromFailedUnpark(_ choice: UnparkRecovery) -> Bool {
        guard let tag = parkedTag, !unparking else { return false }

        switch choice {
        case .retry:
            unpark(tag: tag)

        case .quit:
            Log.ui.note("quitting to resume '\(tag)' from a fresh launch")
            exit(0)

        case .startAfresh:
            // Counted as an unpark, which it replaces, so that a return meanwhile doesn't start a
            // second one over the top of it.
            unparking = true

            // A reset machine runs on the code cache as much as an unparked one does, and QEMU
            // won't start it until the cache is prepared.
            prepareCodeCacheIfNeeded { [weak self] prepared in
                guard let self else { return }
                self.unparking = false

                guard prepared else {
                    Log.qemu.fail("park: can't start afresh without a code cache; asking again")
                    NotificationCenter.default.post(name: AppDelegate.unparkDidFail, object: nil)
                    return
                }

                Log.qemu.note("park: giving up on '\(tag)'; booting Linux afresh")

                // Parked until the reset has actually been asked for. Let go of before then, a
                // failure would leave a parked machine that nothing ever tries to bring back.
                guard self.qemu?.requestRecoveryBoot() == .started else {
                    Log.qemu.fail("park: the reset didn't go through; asking again")
                    NotificationCenter.default.post(name: AppDelegate.unparkDidFail, object: nil)
                    return
                }
                self.parkedTag = nil
            }
        }

        return true
    }

    /// Does whatever was waiting on an unpark.
    private func unparkDidFinish(unparked: Bool) {
        unparking = false

        guard unparked else {
            // Still parked, and QEMU won't run it. What was in memory is in the snapshot on disk,
            // which the next launch would try again.
            //
            // Not decided here: trying again, quitting to try from a fresh launch, and a cold boot
            // each cost something different, and only one of them loses the session. Left parked
            // meanwhile, which is safe; a return with the question unanswered simply tries again.
            Log.qemu.fail("park: could not bring the session back; asking what to do")
            NotificationCenter.default.post(name: AppDelegate.unparkDidFail, object: nil)
            return
        }

        parkedTag = nil
        Log.jit.note(
            "backend: back from the park on \(Backend.current?.name ?? "?"), JIT buffers "
                + (Backend.nativePrepared ? "prepared" : "not prepared"))
        Backend.conditionsMayHaveChanged()

        // Away again before the load finished. It's running now, so it gets saved (and parked)
        // again, as if it had just been backgrounded.
        if away.load(ordering: .relaxed) {
            saveOnLeaving()
            return
        }

        Vcpus.machineMayHaveChanged()

        Log.ui.note("unparked; the machine is running again")
        NotificationCenter.default.post(name: AppDelegate.machineIsBack, object: nil)
    }

    /// Attempts to background the app to Picture in Picture.
    func backgroundToPip() -> Bool {
        /*
        if let term = ViewController.active?.terminal {

            // Create a controller for Picture in Picture.
            pipController = AVPictureInPictureController(contentSource: term.getPiPSource())
            if pipController == nil {
                return false
            }

            pipController?.startPictureInPicture()
        }
        */

        return false
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        Log.ui.note("device locked; protected data is going away")
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        Log.ui.note("device unlocked")
    }

}
