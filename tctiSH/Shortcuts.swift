//
//  Shortcuts.swift
//  What tctiSH's Shortcuts actions share, and the phrases they're offered by.
//
//  Copyright © 2026 Ara Adkins.
//

import AppIntents
import Foundation

// The actions run in tctiSH's process, which iOS launches in the background if it isn't running. It
// does not result in a VM boot.

/// Whether a Set action turns something on or off, or toggles it: the choice
/// Apple's Set actions offer.
enum SwitchOperation: String, AppEnum {
    case turn
    case toggle

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Operation"

    static let caseDisplayRepresentations: [SwitchOperation: DisplayRepresentation] = [
        .turn: "Turn",
        .toggle: "Toggle",
    ]
}

/// The state a Set action turns something to.
enum SwitchState: String, AppEnum {
    case on
    case off

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "State"

    static let caseDisplayRepresentations: [SwitchState: DisplayRepresentation] = [
        .on: "On",
        .off: "Off",
    ]
}

/// Every tctiSH action. Each one's perform() must start with `try
/// refuseUnlessAllowed()`, after its log line; `make lint` checks both.
protocol TctishIntent: AppIntent {}

/// A Set action, with the operation and state parameters each declares. The
/// parameters themselves can't be shared: App Intents reads them from each
/// action's source.
protocol SwitchIntent: TctishIntent {
    var operation: SwitchOperation { get }
    var state: SwitchState { get }
}

extension SwitchIntent {
    /// What a switch at `current` becomes under `operation` and `state`.
    func target(from current: Bool) -> Bool {
        operation == .toggle ? !current : state == .on
    }
}

/// Why an action couldn't do what it was asked. Shortcuts shows the message.
struct ActionError: Error, CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource

    init(_ message: LocalizedStringResource) {
        localizedStringResource = message
    }
}

extension TctishIntent {
    /// Throws unless Let Shortcuts Run Actions is on, under Settings >
    /// Security.
    ///
    /// Read with its default spelled out, rather than through the defaults
    /// tctiSH registers at launch: an action run before those are registered
    /// would otherwise find the setting off.
    func refuseUnlessAllowed() throws {
        let key = AppSetting.allowShortcutActions.rawValue
        guard UserDefaults.standard.object(forKey: key) as? Bool == false else { return }
        Log.ui.note("shortcut: refused, as Let Shortcuts Run Actions is off")
        throw ActionError(
            "Let Shortcuts Run Actions is off. Turn it on in tctiSH, under Settings > Security.")
    }
}

extension NotificationCenter {
    /// Waits up to `seconds` for `name` to be posted. Returns whether it was.
    @MainActor
    func next(_ name: Notification.Name, within seconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            var observer: NSObjectProtocol?
            var answered = false

            func answer(_ posted: Bool) {
                guard !answered else { return }
                answered = true
                if let token = observer {
                    removeObserver(token)
                    observer = nil
                }
                continuation.resume(returning: posted)
            }

            observer = addObserver(forName: name, object: nil, queue: .main) { _ in answer(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { answer(false) }
        }
    }
}

// MARK: - Phrases

/// The actions offered in Shortcuts and to Siri.
struct TctishShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SetDirectConnectIntent(),
            phrases: ["Turn \(\.$state) Direct Connect in \(.applicationName)"],
            shortTitle: "Direct Connect",
            systemImageName: "point.3.connected.trianglepath.dotted")
        AppShortcut(
            intent: SetDirectConnectIntent(operation: .toggle),
            phrases: ["Toggle Direct Connect in \(.applicationName)"],
            shortTitle: "Toggle Direct Connect",
            systemImageName: "point.3.connected.trianglepath.dotted")
        AppShortcut(
            intent: GetJitRouteIntent(),
            phrases: [
                "Get the JIT route in \(.applicationName)",
                "How does \(.applicationName) get JIT",
            ],
            shortTitle: "JIT Route",
            systemImageName: "bolt")
        #if TCTISH_TUNNEL
            AppShortcut(
                intent: SetLoopbackTunnelIntent(),
                phrases: ["Turn \(\.$state) the loopback in \(.applicationName)"],
                shortTitle: "tctiSH Loopback",
                systemImageName: "arrow.uturn.backward.circle")
            AppShortcut(
                intent: SetLoopbackTunnelIntent(operation: .toggle),
                phrases: ["Toggle the loopback in \(.applicationName)"],
                shortTitle: "Toggle tctiSH Loopback",
                systemImageName: "arrow.uturn.backward.circle")
            AppShortcut(
                intent: GetLoopbackTunnelIntent(),
                phrases: ["Get the loopback status in \(.applicationName)"],
                shortTitle: "Loopback Status",
                systemImageName: "info.circle")
        #endif
    }
}
