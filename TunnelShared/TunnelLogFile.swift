//
//  TunnelLogFile.swift
//  Where the bundled tunnel's log is kept, for the tunnel and the app alike.
//
//  Copyright © 2026 Ara Adkins.
//

import Foundation

/// The bundled tunnel's log: a file in the app group's container, which the
/// Tunnel extension writes and tctiSH reads back in Debug Tools.
///
/// The extension is a separate process that can't reach the app's container, so
/// its lines can't go in `LogFile`. Like `LogFile`, it is rotated at `fileCap`,
/// keeping one older part.
enum TunnelLogFile {

    /// How large the log may grow before it is rotated.
    static let fileCap = 1 << 20

    /// The app group the app shares with its tunnel, named after the app's
    /// bundle identifier.
    static func appGroup(forApp identifier: String) -> String {
        "group.\(identifier)"
    }

    /// The log, or nil when the app group's container can't be reached, as in a
    /// build not signed with the group.
    static func url(forApp identifier: String) -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup(forApp: identifier))?
            .appendingPathComponent("Library/Logs/tctiSH", isDirectory: true)
            .appendingPathComponent("Tunnel.log")
    }

    /// Where the log's older part goes when it's rotated.
    static func older(_ file: URL) -> URL {
        URL(fileURLWithPath: file.path + ".1")
    }
}
