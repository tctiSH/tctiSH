//
//  TunnelLog.swift
//  The tunnel's logging, to the unified log and to a file the app can read.
//
//  Copyright © 2026 Ara Adkins.
//

import Foundation
import os

/// Logs a line to the unified log, under the app's network subsystem, and to
/// `TunnelLogFile`.
///
/// Rarely used: the tunnel logs its starts, stops and failures, never single
/// packets.
enum TunnelLog {

    /// The app's bundle identifier: this extension's, less its last part.
    private static let app: String = {
        let tunnel = Bundle.main.bundleIdentifier ?? "io.ara.tctiSH.Tunnel"
        let parts = tunnel.split(separator: ".")
        return parts.count > 1 ? parts.dropLast().joined(separator: ".") : tunnel
    }()

    /// The same subsystem as the app's network lines, so Console shows the
    /// tunnel beside the app.
    private static let logger = Logger(subsystem: "\(app).network", category: "network")

    /// Where every write happens, so the tunnel never waits on the disk.
    /// Serial, and the only thing that touches the state below.
    private static let queue = DispatchQueue(label: "io.ara.tctiSH.tunnel-log", qos: .utility)

    /// The log file, or -1 if it isn't open.
    private static var descriptor: Int32 = -1

    /// How much of the current part has been written, counting what was there
    /// when it was opened.
    private static var written = 0

    private static let lineFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return format
    }()

    static func note(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        append(level: nil, message)
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        append(level: "error", message)
    }

    /// Waits for every line so far to be written.
    static func flush() {
        queue.sync {}
    }

    /// Adds a line to the file. Returns at once.
    ///
    /// The date is in each line, unlike in `LogFile`, as one file spans every
    /// time the tunnel runs.
    private static func append(level: String?, _ message: String) {
        let when = Date()

        queue.async {
            guard let file = TunnelLogFile.url(forApp: app) else { return }
            if descriptor < 0 { open(file) }
            guard descriptor >= 0 else { return }

            let prefix = level.map { "\($0): " } ?? ""
            let line = "\(lineFormat.string(from: when)) network \(prefix)\(message)\n"

            // One write(2) per line on an O_APPEND descriptor, so a line is on disk at once and
            // survives the tunnel being stopped straight afterwards.
            var bytes = Array(line.utf8)[...]
            while !bytes.isEmpty {
                let count = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }

                // A line cut short gets its newline, so the next line doesn't run on from it.
                guard count > 0 else {
                    if bytes.count < line.utf8.count { _ = write(descriptor, "\n", 1) }
                    return
                }
                bytes = bytes.dropFirst(count)
                written += count
            }

            if written >= TunnelLogFile.fileCap {
                close(descriptor)
                descriptor = -1
                Darwin.rename(file.path, TunnelLogFile.older(file).path)
            }
        }
    }

    /// Opens the file for appending, creating it and its folder if need be.
    /// Queue only.
    private static func open(_ file: URL) {
        var directory = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Not worth a backup's space, as with the app's logs.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)

        descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return }

        var status = stat()
        written = fstat(descriptor, &status) == 0 ? Int(status.st_size) : 0
    }
}
