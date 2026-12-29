//
//  VmResources.swift
//  The two sizes the user gets to choose: guest RAM, and the TCG code cache.
//
//  Copyright © 2026 Ara Adkins.
//

import CryptoKit
import Foundation

/// Renders sizes held in MiB.
///
/// MiB because that is the unit QEMU's `tb-size` takes, and keeping one unit
/// end to end avoids a class of conversion bug that would only ever show up as
/// a mysteriously wrong allocation.
enum Mebibytes {

    /// How a size reads in the settings screen.
    static func describe(_ mib: Int) -> String {
        guard mib >= 1024 else { return "\(mib) MiB" }

        if mib % 1024 == 0 {
            return "\(mib / 1024) GiB"
        }

        // The code-cache ladder steps in half-gibibytes, so 1536 has to read as "1.5 GiB" rather
        // than as "1536 MiB" sitting incongruously between two GiB entries.
        return "\(Double(mib) / 1024) GiB"
    }

    /// How a size reads as a QEMU size argument.
    static func qemuArgument(_ mib: Int) -> String {
        mib % 1024 == 0 ? "\(mib / 1024)G" : "\(mib)M"
    }

    /// Parses a QEMU size argument back to MiB, or nil if it isn't one.
    ///
    /// Only the two suffixes this app has ever written are accepted. QEMU's
    /// parser is far more generous, but anything else in our setting came from
    /// somewhere unexpected and is better rejected.
    static func parse(qemuArgument: String) -> Int? {
        let text = qemuArgument.uppercased()

        if let digits = text.dropSuffixIfPresent("G"), let value = Int(digits) {
            return value * 1024
        }
        if let digits = text.dropSuffixIfPresent("M"), let value = Int(digits) {
            return value
        }

        return Int(text)
    }

    /// How much RAM this device has, by the same mechanism used by QEMU.
    static var hostPhysicalMemory: Int {
        let pages = sysconf(_SC_PHYS_PAGES)
        guard pages > 0 else { return 0 }

        return Int(pages) * Int(getpagesize())
    }

    /// How much RAM this device was sold with, in MiB: the reported figure
    /// rounded up to a whole GiB.
    ///
    /// `_SC_PHYS_PAGES` counts what the kernel manages, which is always
    /// somewhat less than what is fitted, so a 12 GiB phone does not report 12
    /// GiB. That matters wherever a proportion of "the device" is meant, since
    /// the shortfall is enough to push a result across a boundary. Fitted RAM
    /// comes in whole gibibytes, so rounding up recovers it.
    ///
    /// Only for proportions. Anything accounting for what actually fits wants
    /// `hostPhysicalMemory` itself.
    static var hostInstalledMemory: Int {
        let physical = hostPhysicalMemory / (1024 * 1024)
        guard physical > 0 else { return 0 }

        return (physical + 1023) / 1024 * 1024
    }
}

extension String {
    /// The receiver without `suffix`, or nil if it didn't end in it.
    fileprivate func dropSuffixIfPresent(_ suffix: String) -> String? {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : nil
    }
}

// MARK: - Guest RAM

/// How much memory the guest is given.
///
/// Stored as the QEMU `-m` argument rather than as a number, because that is
/// what this setting has always held and what `last_memory` is compared
/// against.
enum VmMemory {

    /// Every amount offered, smallest first.
    static let sizes = [
        256, 512, 1024, 2048, 3072, 4096, 5120, 6144, 8192, 12288, 16384, 24576, 32768,
    ]

    /// What the guest gets when nothing has been chosen.
    static let defaultSize = 1024

    // MARK: What is safe to offer

    /// Set aside for iOS, the app outside QEMU, and the terminal, estimated.
    private static let reservedForTheSystem = 1536

    /// The largest amount worth recommending on this device.
    ///
    /// Two limits, whichever is encountered first:
    ///
    /// * **Half of Installed RAM:** Guest pages are committed lazily, so `-m 8G`
    ///   does not cost 8 GiB on the spot, but a guest that runs for a while
    ///   fills its page cache and drifts toward the limit anyway, so the
    ///   ceiling has to be picked as though it will. Half of what the device
    ///   was sold with rather than of what it reports as the reported figure is always a
    ///   little short.
    /// * **Remaining After System and Code Cache.** The code cache is the term
    ///   that makes this worth computing rather than hard-coding: on iOS
    ///   every page of it is written during blessing, so it is fully resident
    ///   from the moment the VM starts. Choosing a 2 GiB cache really does take
    ///   2 GiB away from what the guest can safely be given, and the point of
    ///   splitting these two settings is that the menu now says so.
    static var recommendedCeiling: Int {
        recommendedCeiling(blessed: CodeCache.blessingExpected)
    }

    /// The same, for a stated JIT arrangement rather than the expected one.
    ///
    /// Parameterized so the screen can show both. They differ by the whole of
    /// the code cache.
    static func recommendedCeiling(blessed: Bool) -> Int {
        let physical = Mebibytes.hostPhysicalMemory / (1024 * 1024)

        // A device that won't say how much memory it has is not a device to make confident
        // recommendations about.
        guard physical > 0 else { return defaultSize }

        let half = Mebibytes.hostInstalledMemory / 2
        let remaining = physical - reservedForTheSystem - CodeCache.residentSize(blessed: blessed)

        // Never recommend nothing at all: a device tight enough to fail both tests can still run
        // the smallest guest we offer, and an empty "recommended" section would read as a bug.
        let limit = max(sizes[0], min(half, remaining))

        // Rounded down to an amount actually on the menu. This is shown to the user as the boundary
        // between the two lists.
        return sizes.last { $0 <= limit } ?? sizes[0]
    }

    /// The amounts shown in the main list.
    static var recommended: [Int] {
        let ceiling = recommendedCeiling
        return sizes.filter { $0 <= ceiling }
    }

    /// The amounts shown behind the overflow, which carries a warning.
    static var beyondRecommended: [Int] {
        let ceiling = recommendedCeiling
        return sizes.filter { $0 > ceiling }
    }

    // MARK: The setting

    /// The chosen size, in MiB.
    static var selected: Int {
        get {
            guard let stored = UserDefaults.standard.string(forKey: "memory"),
                let mib = Mebibytes.parse(qemuArgument: stored)
            else {
                return defaultSize
            }

            return mib
        }
        set {
            UserDefaults.standard.set(Mebibytes.qemuArgument(newValue), forKey: "memory")
        }
    }

    /// What to hand QEMU as `-m`.
    static var qemuArgument: String {
        Mebibytes.qemuArgument(selected)
    }

    /// The `-m` the running VM was booted with, exactly as QEMU was handed it.
    ///
    /// Not `qemuArgument`, which is the setting as it stands: that can move
    /// while the VM runs, and a session saved afterwards is still the old size.
    /// Nil only before any boot has been recorded.
    static var bootedArgument: String? {
        UserDefaults.standard.string(forKey: "last_memory")
    }

    /// What the VM was last actually booted with.
    private static var lastBooted: Int {
        guard let stored = UserDefaults.standard.string(forKey: "last_memory"),
            let mib = Mebibytes.parse(qemuArgument: stored)
        else {
            return defaultSize
        }

        return mib
    }

    /// Whether the setting has moved since the last boot.
    ///
    /// A changed value forces a cold boot: guest RAM size is part of the
    /// migration stream, so a snapshot taken at one size cannot be loaded at
    /// another.
    static var changedSinceLastBoot: Bool {
        selected != lastBooted
    }

    /// Records what we are booting with, for the next launch to compare
    /// against.
    static func recordBooted() {
        UserDefaults.standard.set(qemuArgument, forKey: "last_memory")
    }
}

// MARK: - Code cache

/// How large TCG's translation buffer is allowed to be.
///
/// TCTI generates its bytecode into this buffer exactly as JIT generates native
/// code into it (`alloc_code_gen_buffer` is reached either way) so a buffer too
/// small for the working set means the same repeated flush-and-retranslate
/// regardless of the execution mode.
///
/// What differs is only what it costs up front, and that is blessing. Where
/// blessing applies, every page is written before the guest starts
/// (`utils/jit-bless/jit_bless.py:160`), which is both a launch latency and a
/// block of memory resident for the whole session. Where it does not (TCTI, or
/// Catalyst's entitled JIT) the mapping is ordinary lazy anonymous memory and
/// costs only what the guest actually fills.
enum CodeCache {

    /// When the cache is paid for.
    enum Mode: String {

        /// Exactly `ceiling`, taken in full at startup.
        case fixed

        /// Start small and grow towards `ceiling` as the guest needs it.
        case dynamic
    }

    // MARK: The ladder

    /// The sizes offered for Fixed, and the ceilings offered for Dynamic.
    ///
    /// Stops at 2 GiB because that is where QEMU stops:
    /// `MAX_CODE_GEN_BUFFER_SIZE` is 2 GiB on aarch64
    /// (`accel/tcg/translate-all.c:920`), and `size_code_gen_buffer()` clamps
    /// to it silently.
    static let sizes = [512, 1024, 1536, 2048]

    /// The sizes Dynamic steps through, in MiB.
    ///
    /// Doubling at first and then in half-gibibytes. The first rung has to make
    /// the launch cheap and has to be small enough that a busy guest actually
    /// fills it. By the time two expansions have been agreed to the guest is
    /// clearly doing something heavy, and being asked again every 128 MiB would
    /// be worse than paying for a bigger jump less often.
    ///
    /// The rungs are a judgement about how much freeze is worth how much
    /// headroom, and a formula would hide that behind arithmetic that looks
    /// more principled than it is.
    static let growthLadder = [128, 256, 512, 1024, 1536, 2048]

    /// Where Dynamic starts.
    static var dynamicInitial: Int { growthLadder.first ?? 128 }

    /// Stored in place of a size to mean "whatever QEMU would have picked".
    ///
    /// Zero rather than an optional in the defaults, because `UserDefaults`
    /// gives back zero for a key it has never seen, and that is exactly what
    /// this should mean for a fresh install.
    static let autoCeiling = 0

    // MARK: Auto

    /// What QEMU's heuristic comes to on this device.
    ///
    /// `size_code_gen_buffer()` with `tb_size == 0`
    /// (`accel/tcg/translate-all.c:964`): an eighth of host RAM, capped at 1
    /// GiB -- so it never reaches the 2 GiB ceiling however large the device,
    /// which is why Auto is the cheap option rather than the generous one.
    ///
    /// Reproduced here rather than asked of QEMU because settings has to show
    /// the number even when there may not be a VM to ask.
    static var autoSize: Int {
        let physical = Mebibytes.hostPhysicalMemory / (1024 * 1024)

        // DEFAULT_CODE_GEN_BUFFER_SIZE, after its MIN against the aarch64 maximum.
        let uncapped = 1024

        let chosen = physical > 0 ? min(uncapped, physical / 8) : uncapped

        // MIN_CODE_GEN_BUFFER_SIZE and MAX_CODE_GEN_BUFFER_SIZE respectively.
        return max(1, min(chosen, 2048))
    }

    // MARK: The setting

    static var defaultMode: Mode {
        #if targetEnvironment(macCatalyst)
            return .fixed
        #else
            return .dynamic
        #endif
    }

    static var mode: Mode {
        get {
            let stored = UserDefaults.standard.string(forKey: "code_cache_mode") ?? ""
            return Mode(rawValue: stored) ?? defaultMode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "code_cache_mode")
        }
    }

    /// The size chosen, or nil for "whatever QEMU would have picked".
    ///
    /// One stored value for both modes, because they mean the same thing -- how
    /// large the cache may ever get -- so switching between them doesn't
    /// silently discard the size just picked.
    static var chosenCeiling: Int? {
        get {
            let stored = UserDefaults.standard.integer(forKey: "code_cache_ceiling")
            return sizes.contains(stored) ? stored : nil
        }
        set {
            UserDefaults.standard.set(newValue ?? autoCeiling, forKey: "code_cache_ceiling")
        }
    }

    /// The ceiling actually in force, in MiB.
    static var ceiling: Int {
        chosenCeiling ?? autoSize
    }

    /// Whether the ceiling is being left to QEMU's heuristic.
    static var ceilingIsAutomatic: Bool {
        chosenCeiling == nil
    }

    /// How large a buffer QEMU maps.
    static var allocationSize: Int {
        sizes.last ?? 2048
    }

    /// How much of that mapped buffer QEMU prepares at boot, in MiB.
    static var initialSize: Int {
        switch mode {
        case .fixed: return ceiling
        case .dynamic: return min(dynamicInitial, ceiling)
        }
    }

    /// Whether the cache is expected to be blessed: at launch under Always JIT,
    /// or at a switch to JIT in the Dynamic modes.
    static var blessingExpected: Bool {
        guard ExecutionMode.setting != .never else {
            return false
        }

        #if targetEnvironment(macCatalyst)
            return false
        #else
            return true
        #endif
    }

    /// How much memory the cache costs up front, blessed or not.
    ///
    /// The initial size rather than the ceiling, because that is what is taken
    /// at boot. Dynamic's whole purpose is that its ceiling costs nothing until
    /// it is reached.
    static func residentSize(blessed: Bool) -> Int {
        blessed ? initialSize : 0
    }

    /// What to hand QEMU as the `tb-size` accelerator property, in MiB.
    static var tbSizeArgument: Int {
        allocationSize
    }

    /// How this setting reads in a single line, for a settings row or the log.
    static var summary: String {
        let size = Mebibytes.describe(ceiling)

        switch mode {
        case .fixed:
            return ceilingIsAutomatic ? "Auto, \(size)" : size
        case .dynamic:
            return ceilingIsAutomatic ? "Dynamic, auto (\(size))" : "Dynamic, up to \(size)"
        }
    }

    // MARK: Change detection

    /// What the VM was last actually booted with.
    static var bootSignature: String {
        "\(allocationSize)/\(initialSize)"
    }

    private static var lastBooted: String {
        UserDefaults.standard.string(forKey: "last_code_cache") ?? bootSignature
    }

    /// Whether the size has moved since the last boot.
    ///
    /// Unlike guest RAM this does not invalidate a snapshot, so nothing forces
    /// a cold boot here. It is tracked so that the UI can say the change hasn't
    /// taken effect yet.
    static var changedSinceLastBoot: Bool {
        bootSignature != lastBooted
    }

    /// Records what we are booting with, for the next launch to compare
    /// against.
    static func recordBooted() {
        UserDefaults.standard.set(bootSignature, forKey: "last_code_cache")
        launchedInitialSize = initialSize
    }

    /// What this launch prepared at boot, in MiB, or nil before it has booted.
    ///
    /// Not `initialSize`, which follows the settings and so describes the next
    /// launch. QEMU laid its regions out for this figure, and preparing any
    /// less than it could leave an invalid region handed out.
    private(set) static var launchedInitialSize: Int?
}

// MARK: - Snapshot compatibility

/// Whether snapshots written by a previous run can still be loaded.
///
/// A snapshot is a migration stream: the whole machine, including guest RAM
/// with a kernel already running in it. It is loadable only by something that
/// builds the same machine. Three separate things can break that, and the
/// failure always arrives late as device state is partly restored before
/// anything notices, so all three are treated as fatal and force a cold boot.
///
/// The epoch is the concatenation of all three. Any change to any of them makes
/// this build's epoch differ from what the last boot recorded, which is what
/// `changedSinceLastBoot` reports.
enum VmSnapshots {

    /// QEMU's migration stream version.
    ///
    /// Hand-maintained; bump on a QEMU upgrade, and when the fork changes what
    /// a device saves (the suffix follows the fork's `-tctish.N` tags). There
    /// is no compatibility guarantee across versions.
    static let migrationEpoch = "qemu-11.1.2-tctish.3"

    /// The shape of the machine QEMU is told to build.
    ///
    /// Derived, not declared: `qemu_machine_signature()` returns the literal
    /// portion of the QEMU command line (the devices, the topology, the guest
    /// command line) built from the very list `qemu_thread` hands to QEMU.
    /// Adding a device or changing the topology therefore invalidates stale
    /// snapshots on its own, with nobody having to remember to say so.
    ///
    /// A snapshot records the state of each device, so restoring one into a
    /// differently-shaped machine fails. The change that prompted this was
    /// dropping `-smp 4,sockets=4,cores=1,threads=1` for a plain `-smp 4`,
    /// which the 6.18 kernel's `CONFIG_ACPI` made correct -- an edit that looks
    /// cosmetic and invalidates every snapshot in existence.
    static var machineEpoch: String {
        shortDigest(of: Data(String(cString: qemu_machine_signature()).utf8))
    }

    /// The first eight bytes of a SHA-256, as hex.
    ///
    /// Truncated as this is not a security boundary: the input is our build
    /// rather than anything an attacker supplies, and 64 bits is far past where
    /// an accidental collision between two machine definitions is worth
    /// worrying about.
    private static func shortDigest(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A digest of the guest kernel and initramfs actually bundled.
    ///
    /// Derived rather than hand-maintained, because this is the component that
    /// moves most often and is the one that would certainly be forgotten. The
    /// snapshot contains a running instance of *this* kernel; resuming it under
    /// a different one is not meaningful even when QEMU permits it.
    ///
    /// Digesting 15 MB is not free, so it is cached against a key that is cheap
    /// to compute and changes whenever the files could have: the bundle's path,
    /// the app version and the two file sizes. A normal launch reads the cached
    /// value and touches neither file.
    ///
    /// The path is what makes that true. iOS gives every install a separate
    /// container, so a new build always misses the cache and is digested once.
    /// Version and sizes alone would not do it during development, where the
    /// version stays put between builds and a rebuilt image can compress to
    /// exactly the old size, and this would then describe the _previous_ guest,
    /// and a snapshot of it would be resumed into the new one.
    static var guestEpoch: String {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"

        // Built the same way QEMUInterface builds them, deliberately: digesting a file QEMU is not
        // actually given would describe the wrong machine, and `path(forResource:)` searches in
        // ways a literal path does not.
        guard let resources = bundle.resourcePath else {
            Log.qemu.warn("snapshot epoch: no resource path; staleness detection is degraded")
            return "guest-absent"
        }

        let kernel = resources + "/bzImage"
        let initrd = resources + "/initrd.img"

        guard FileManager.default.fileExists(atPath: kernel),
            FileManager.default.fileExists(atPath: initrd)
        else {
            // Loud, because the quiet version of this is a constant that never changes -- which
            // would silently switch off exactly the check this property exists to make.
            Log.qemu.warn(
                "snapshot epoch: guest images missing from the bundle; staleness "
                    + "detection is degraded")
            return "guest-absent"
        }

        let sizeOf: (String) -> Int = { path in
            (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        }
        let cacheKey = "\(resources)|\(version)|\(sizeOf(kernel))|\(sizeOf(initrd))"

        let defaults = UserDefaults.standard
        if defaults.string(forKey: "guest_epoch_key") == cacheKey,
            let cached = defaults.string(forKey: "guest_epoch_value")
        {
            return cached
        }

        var hasher = SHA256()
        for path in [kernel, initrd] {
            guard
                let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
            else {
                Log.qemu.warn(
                    "snapshot epoch: could not read \(path); staleness detection is "
                        + "degraded")
                return "guest-unreadable"
            }
            hasher.update(data: data)
        }
        let digest = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()

        defaults.set(cacheKey, forKey: "guest_epoch_key")
        defaults.set(digest, forKey: "guest_epoch_value")
        return digest
    }

    /// Everything a snapshot has to agree with, as one string.
    static var epoch: String {
        "\(migrationEpoch)+\(machineEpoch)+\(guestEpoch)"
    }

    /// What a saved session records about the machine that saved it, and has to
    /// match to be resumed: `epoch`, plus the guest RAM size.
    ///
    /// Kept with each disk's resume pointer, where `epoch` alone is only
    /// recorded once for the app. The resume pointers are per disk, so an app
    /// wide record only ever speaks for the disk that was open when it changed:
    /// switch disks, then change memory or update tctiSH, and the other disk's
    /// session would be resumed into a machine that can't hold it.
    ///
    /// RAM is here and not in `epoch` because changing it isn't an upgrade:
    /// nothing needs discarding, and the snapshot is good again if the size is
    /// changed back.
    static func resumeStamp(memory: String) -> String {
        "\(epoch)+ram-\(memory)"
    }

    /// What the last boot wrote here, or empty on a fresh install.
    static var lastBooted: String {
        UserDefaults.standard.string(forKey: "last_snapshot_epoch") ?? ""
    }

    /// Whether anything on disk was written by a build that made a different
    /// machine.
    ///
    /// True on a fresh install as well, where there is simply nothing recorded
    /// yet, and true exactly once for everyone upgrading from a build that
    /// recorded only the QEMU version under the old `last_migration_epoch` key.
    static var changedSinceLastBoot: Bool {
        lastBooted != epoch
    }

    /// Records the epoch, once the stale snapshots have actually been dealt
    /// with.
    static func recordBooted() {
        UserDefaults.standard.set(epoch, forKey: "last_snapshot_epoch")
    }
}

// MARK: - The plain settings

/// The settings that are simply stored and read back.
enum AppSetting: String {
    case resumeBehavior = "resume_behavior"
    case bootSnapshot = "boot_snapshot"
    case diskName = "disk_name"
    case jitMode = "jit_mode"
    case flushJitBuffers = "flush_jit_buffers"
    case loopbackPinned = "loopback_pinned"
    case loopbackPinnedAddress = "loopback_pinned_address"
    case tunnelStartsForJit = "tunnel_starts_for_jit"
    case directConnect = "direct_connect"
    case rcg = "rcg"
    case fontSize = "font_size"
    case terminalFont = "terminal_font"
    case terminalLigatures = "terminal_ligatures"
    case codeCacheNotifications = "code_cache_notifications"
    case keepRunningInBackground = "keep_running_in_background"
    case keepRunningIndefinitely = "keep_running_indefinitely"
    case parkInBackground = "park_in_background"
    case releaseCodeCacheInBackground = "release_code_cache_in_background"
    case fileCacheBudget = "file_cache_budget"
    case sharedFolderWriteBack = "shared_folder_write_back"
    case keepScreenAwake = "keep_screen_awake"
    case pinnedKeys = "pinned_keys"
    case hideKeyBarWithHardwareKeyboard = "hide_key_bar_with_hardware_keyboard"
    case sendShortcutsToLinux = "send_shortcuts_to_linux"
    case arrowRepeatDelay = "arrow_repeat_delay"
    case accentColor = "accent_color"
    case allowClipboardRead = "allow_clipboard_read"
    case allowShortcutActions = "allow_shortcut_actions"
    case scrollback = "scrollback"
    case ttys = "ttys"
    case stepThroughSystemTTYs = "step_through_system_ttys"
    case showKernelLog = "show_kernel_log"
    case showVmManagement = "show_vm_management"
    case ttyDefaultNames = "tty_default_names"
    case keepProgramsWhenClosingWindow = "keep_programs_when_closing_window"
    case defaultCommand = "default_command"
    case darkTerminalTheme = "dark_terminal_theme"
    case lightTerminalTheme = "light_terminal_theme"
    case customTerminalThemes = "custom_terminal_themes"

    var string: String {
        UserDefaults.standard.string(forKey: rawValue) ?? ""
    }

    var integer: Int {
        UserDefaults.standard.integer(forKey: rawValue)
    }

    var bool: Bool {
        UserDefaults.standard.bool(forKey: rawValue)
    }

    var strings: [String] {
        UserDefaults.standard.stringArray(forKey: rawValue) ?? []
    }

    var doubles: [Double] {
        UserDefaults.standard.array(forKey: rawValue) as? [Double] ?? []
    }

    var data: Data? {
        UserDefaults.standard.data(forKey: rawValue)
    }

    var stringsByKey: [String: String] {
        UserDefaults.standard.dictionary(forKey: rawValue) as? [String: String] ?? [:]
    }

    func set(_ value: String) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    func set(_ value: Int) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    func set(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    func set(_ value: [String]) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    func set(_ value: [Double]) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    func set(_ value: Data) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    func set(_ value: [String: String]) {
        UserDefaults.standard.set(value, forKey: rawValue)
    }

    /// Back to the registered default, or to nothing if there isn't one.
    func clear() {
        UserDefaults.standard.removeObject(forKey: rawValue)
    }
}
