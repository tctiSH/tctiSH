//
//  KeepRunning.swift
//  Keeps Linux running after tctiSH leaves the foreground.
//
//  Copyright © 2026 Ara Adkins.
//

import Atomics
import BackgroundTasks
import UIKit

/// The Keep Running setting: when tctiSH leaves the foreground, Linux carries
/// on under a continued processing task (`BGContinuedProcessingTask`) instead
/// of being suspended once the session is saved. The system shows the task as a
/// Live Activity whose subtitle steps through each terminal's latest line.
///
/// The session is still saved on leaving, without being parked, so that closing
/// the app from the app switcher still leaves a session to come back to. When
/// the task ends while the app is away the session is saved again (and parked,
/// if configured to do so). Coming back ends the task, and nothing is saved.
///
/// iOS judges the task by its progress, which a running machine doesn't really
/// have. It takes the rate as the fraction done over the minutes since the
/// start, and expects 50% in the first 10 minutes on iPad (5 on iPhone). It
/// asks whether to carry on if the task is behind that pace at the first check,
/// or falls more than 20% below it later; unanswered, the task ends about a
/// minute later. A fraction held under 100% must eventually fall behind.
///
/// By default, the fraction follows a curve that levels off just under 100%,
/// two thirds of the way by the first check. That passes the first check, and
/// iOS asks after about 24 minutes on iPad (about 12 on iPhone, by the same
/// rule); once someone answers Continue, only the regular updates matter. With
/// Run Indefinitely on, the progress instead rises at a steady rate that stays
/// ahead of the pace, reaching 100% after `timeToFull` and carrying on past it,
/// so iOS never queries the user. Past 100%, the Live Activity shows a
/// checkmark and no longer gives the user a direct means to stop the task: only
/// coming back to the app (or force quitting the app) ends it.
///
/// Main thread only, except for `isKeepingRunning`.
final class KeepRunning {

    static let shared = KeepRunning()

    private init() {}

    /// The Live Activity's title, and its subtitle while there's no terminal to
    /// show a line from.
    private static let title = "VM Running"
    private static let noTerminalSubtitle = "No terminals available"

    /// How often the progress moves and the subtitle steps to the next
    /// terminal. iOS ends a task that goes 30 seconds without progress.
    private static let interval: TimeInterval = 5

    /// When iOS first checks the pace: after 10 minutes on iPad, 5 on iPhone.
    private static var firstPaceCheck: TimeInterval {
        UIDevice.current.userInterfaceIdiom == .pad ? 10 * 60 : 5 * 60
    }

    /// The default curve's time constant, which puts the fraction two thirds of
    /// the way by `firstPaceCheck`: 1 - e^(-t/τ) = 2/3 there.
    private static var curveTimeConstant: TimeInterval { firstPaceCheck / log(3) }

    /// With Run Indefinitely, how long the progress takes to reach 100%: fast
    /// enough to stay ahead of the pace iOS expects, with some margin.
    private static var timeToFull: TimeInterval {
        UIDevice.current.userInterfaceIdiom == .pad ? 15 * 60 : 8 * 60
    }

    /// The longest latest line the subtitle shows, in characters.
    private static let lineLimit = 120

    /// Whether a task is keeping the machine running, or is about to. Any
    /// thread: a save reads it off the main thread, to decide at the last
    /// moment whether to park.
    var isKeepingRunning: Bool { keepingRunning.load(ordering: .relaxed) }

    private let keepingRunning = ManagedAtomic<Bool>(false)

    /// The running task, and what goes with it.
    private struct Running {

        /// The `BGContinuedProcessingTask`, held as `AnyObject` because that
        /// type needs iOS 26.
        let task: AnyObject

        /// When it started, in `systemUptime`, which doesn't jump.
        let started: TimeInterval

        /// Whether its progress carries on past 100%: Run Indefinitely, read
        /// when it started.
        let indefinitely: Bool

        /// Moves the progress on and steps the subtitle, every `interval`.
        let timer: DispatchSourceTimer

        /// Counts up to step through the user TTYs, whose number can change.
        var nextTTY = 0

        /// What the subtitle shows now, so an unchanged one isn't sent again.
        var subtitle: String?
    }

    private var running: Running? {
        didSet { holdingChanged() }
    }

    /// A task submitted and not yet started, or nil.
    private var pendingIdentifier: String? {
        didSet { holdingChanged() }
    }

    private func holdingChanged() {
        keepingRunning.store(running != nil || pendingIdentifier != nil, ordering: .relaxed)
    }

    /// Submits the task if the setting is on and none is held. Returns whether
    /// one now keeps the machine running: if not, the app saves as usual.
    /// Called as the app enters the background, while iOS still counts it as in
    /// front, which is the only time it accepts the request.
    func enteredBackground() -> Bool {
        guard !isKeepingRunning else { return true }
        guard AppSetting.keepRunningInBackground.bool else { return false }
        guard #available(iOS 26.0, *) else { return false }

        // Unique each time: registering an identifier twice kills the app. Info.plist allows
        // anything under `io.ara.tctiSH.keep-running.`, and BackgroundTasks accepts that wildcard
        // only because it starts with the bundle identifier, case included.
        let identifier = "io.ara.tctiSH.keep-running.\(UUID().uuidString.prefix(8))"
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier, using: .main
        ) { [weak self] task in
            guard let self, let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            adopt(task)
        }
        guard registered else {
            Log.ui.warn("keep running: couldn't register \(identifier)")
            return false
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: Self.title, subtitle: Self.noTerminalSubtitle)
        // Now or not at all: a task queued for later would start with the machine already saved and
        // stopped.
        request.strategy = .fail

        pendingIdentifier = identifier
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            pendingIdentifier = nil
            Log.ui.warn("keep running: task refused: \(error)")
            return false
        }

        Log.ui.note("keep running: submitted \(identifier)")
        return true
    }

    /// Ends the task now that the app is back in the foreground, or withdraws
    /// one not started yet. Nothing needs saving.
    func willEnterForeground() {
        guard #available(iOS 26.0, *) else { return }

        if let pendingIdentifier {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pendingIdentifier)
            self.pendingIdentifier = nil
            Log.ui.note("keep running: withdrew \(pendingIdentifier) before it started")
        }

        guard let task = running?.task as? BGContinuedProcessingTask else { return }
        finish(task, success: true, because: "back in the foreground")
    }

    @available(iOS 26.0, *)
    private func adopt(_ task: BGContinuedProcessingTask) {
        // Withdrawn since it was submitted: the app came back first.
        guard pendingIdentifier == task.identifier else {
            task.setTaskCompleted(success: true)
            return
        }

        // The system can say why it is ending the task through a handler that isn't public. Only
        // one handler may be set, so this sets the private one where it exists, and the public one
        // otherwise. The reason is used for logging.
        let withReason = NSSelectorFromString("setExpirationHandlerWithReason:")
        if task.responds(to: withReason) {
            let handler: @convention(block) (Int) -> Void = { [weak self, weak task] reason in
                DispatchQueue.main.async {
                    guard let self, let task else { return }
                    self.expired(task, why: Self.describe(reason: reason))
                }
            }
            task.perform(withReason, with: unsafeBitCast(handler, to: AnyObject.self))
        } else {
            task.expirationHandler = { [weak self, weak task] in
                DispatchQueue.main.async {
                    guard let self, let task else { return }
                    self.expired(task, why: "ended by iOS or the user")
                }
            }
        }

        let indefinitely = AppSetting.keepRunningIndefinitely.bool
        task.progress.totalUnitCount = Int64(
            (indefinitely ? Self.timeToFull : Self.curveTimeConstant) / Self.interval)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval)
        timer.setEventHandler { [weak self] in self?.tick() }

        pendingIdentifier = nil
        running = Running(
            task: task, started: ProcessInfo.processInfo.systemUptime,
            indefinitely: indefinitely, timer: timer)
        showNextLine()
        timer.resume()

        Log.ui.note(
            "keep running: task \(task.identifier) started"
                + (indefinitely ? ", indefinitely" : ""))
    }

    /// What the private expiration handler's reason means, as seen on iPadOS
    /// 27.
    private static func describe(reason: Int) -> String {
        switch reason {
        case 0: "ended by iOS"
        case 1: "ended by iOS, as too slow and not continued"
        case 2: "stopped by the user"
        default: "ended for reason \(reason)"
        }
    }

    @available(iOS 26.0, *)
    private func tick() {
        guard let running, let task = running.task as? BGContinuedProcessingTask else { return }

        // Each update has to raise the completed count, or iOS ignores it and the task stalls, so
        // the count goes up by one every tick and catches up with the time if ticks were missed.
        let elapsed = ProcessInfo.processInfo.systemUptime - running.started
        let progress = task.progress
        let completed = max(progress.completedUnitCount + 1, Int64(elapsed / Self.interval))

        // By default the total puts the fraction on the curve, and stays above the completed count
        // so that the fraction stays under 100%.
        if !running.indefinitely {
            let fraction = 1 - exp(-max(elapsed, Self.interval) / Self.curveTimeConstant)
            let total = Int64((Double(completed) / fraction).rounded(.up))
            progress.totalUnitCount = max(total, completed + 1)
        }
        progress.completedUnitCount = completed

        showNextLine()
    }

    /// Steps the subtitle to the next user TTY's latest line.
    @available(iOS 26.0, *)
    private func showNextLine() {
        guard var running, let task = running.task as? BGContinuedProcessingTask else { return }

        let ttys = TTYs.shared.users
        let next: String
        if ttys.isEmpty {
            next = Self.noTerminalSubtitle
        } else {
            let tty = ttys[running.nextTTY % ttys.count]
            running.nextTTY += 1
            next = Self.latestLine(of: tty).map { "\(tty.name): \($0)" } ?? tty.name
        }

        if next != running.subtitle {
            running.subtitle = next
            task.updateTitle(Self.title, subtitle: next)
        }
        self.running = running
    }

    /// The last line on a TTY's screen with anything on it, at or above the
    /// cursor, joined to the rows it wraps from. Nil if there is none, or the
    /// TTY has no terminal yet.
    private static func latestLine(of tty: TTY) -> String? {
        guard
            let view = tty.view,
            let screen = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1))
        else { return nil }

        let rows = screen.rows
        guard
            let last = rows.lastIndex(where: {
                $0.absoluteRow <= screen.cursorRow
                    && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
            })
        else { return nil }

        var first = last
        while first > rows.startIndex, rows[first].isWrapped {
            first -= 1
        }
        let line = rows[first...last].map(\.fullText).joined()
            .trimmingCharacters(in: .whitespaces)
        return line.count > lineLimit ? String(line.prefix(lineLimit)) + "…" : line
    }

    @available(iOS 26.0, *)
    private func expired(_ task: BGContinuedProcessingTask, why: String) {
        guard task === running?.task else { return }

        // The machine is let go of first, and the save that follows starts before the task is
        // completed, so that the save's background time is in place before the task's is given
        // back.
        finish(task, success: false, because: why) {
            (UIApplication.shared.delegate as? AppDelegate)?.keepRunningEnded()
        }
    }

    /// Ends the running task, doing `beforeCompleting` once the machine is let
    /// go of.
    @available(iOS 26.0, *)
    private func finish(
        _ task: BGContinuedProcessingTask, success: Bool, because why: String,
        beforeCompleting: () -> Void = {}
    ) {
        let ran = running.map { Int(ProcessInfo.processInfo.systemUptime - $0.started) } ?? 0
        running?.timer.cancel()
        running = nil

        beforeCompleting()
        task.setTaskCompleted(success: success)

        Log.ui.note("keep running: task ended after \(ran)s, \(why)")
    }
}
