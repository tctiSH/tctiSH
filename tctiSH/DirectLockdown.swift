//
//  DirectLockdown.swift
//  Direct Connect's Classic pairing file.
//
//  Copyright © 2026 Ara Adkins.
//

import Foundation
import StikJIT

/// Direct Connect's Classic pairing file
///
/// lockdownd needs a Classic pairing record for anything beyond the basics,
/// which can only be generated over USB by a computer.
enum DirectLockdown {

    /// Where the Classic pairing file is kept: beside the loopback's pairing
    /// file, and visible in Files.
    static var pairingURL: URL {
        JitPairingFile.url.deletingLastPathComponent()
            .appendingPathComponent("classicPairingFile.plist")
    }

    static var hasPairing: Bool {
        FileManager.default.fileExists(atPath: pairingURL.path)
    }

    /// Asks the user for a Classic pairing file and stores it, replacing any
    /// existing file.
    ///
    /// Blocks until the user picks or cancels, so call it off the main thread.
    static func importPairing() -> JitPairingFile.ImportResult {
        guard let source = PairingFilePicker.popUpModalDialog().first else {
            Log.fs.note("direct: Classic pairing file import cancelled")
            return .cancelled
        }

        // Files chosen through the picker live outside the container, so they need the security
        // scope held open for the length of the copy.
        let scoped = source.startAccessingSecurityScopedResource()
        defer {
            if scoped { source.stopAccessingSecurityScopedResource() }
        }

        do {
            let data = try Data(contentsOf: source)
            if let problem = problem(with: data) {
                Log.fs.note("direct: not importing \(source.lastPathComponent): \(problem)")
                return .failed(reason: problem)
            }
            try FileManager.default.createDirectory(
                at: pairingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: pairingURL, options: .atomic)
        } catch {
            Log.fs.note(
                "direct: couldn't import a Classic pairing file: \(error.localizedDescription)")
            return .failed(reason: error.localizedDescription)
        }

        Log.fs.note("direct: imported a Classic pairing file from \(source.lastPathComponent)")
        return .imported
    }

    /// Why `data` isn't a Classic pairing file, or nil if it is one.
    ///
    /// Mostly to catch the loopback's pairing file being chosen instead, which
    /// looks much the same in Files. The keys are the ones idevice can't read a
    /// record without.
    private static func problem(with data: Data) -> String? {
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        guard let record = plist as? [String: Any] else { return "It isn't a pairing file." }

        if record["identifier"] != nil, record["HostID"] == nil {
            return "That is the loopback's pairing file. Direct Connect needs a Classic pairing "
                + "file."
        }
        let needed = [
            "DeviceCertificate", "HostCertificate", "HostID", "HostPrivateKey", "RootCertificate",
            "RootPrivateKey", "SystemBUID", "WiFiMACAddress",
        ]
        let missing = needed.filter { record[$0] == nil }
        return missing.isEmpty
            ? nil
            : "It isn't a Classic pairing file: it has no \(missing.joined(separator: ", "))."
    }

    // MARK: The trial

    /// Why the trial stopped, and how far it got.
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// Opens a direct tunnel with the Classic pairing file, as JIT would, and
    /// lists the services behind it. Describes how far it got, failing or not.
    ///
    /// Blocks for as long as the tunnel takes to open or give up, so never call
    /// it on the main thread.
    static func startSession() throws -> String {
        guard hasPairing else {
            throw Failure(
                description: "No Classic pairing file at \(pairingURL.lastPathComponent).")
        }
        guard let local = DirectRouteProbe.localAddress() else {
            throw Failure(description: "No Wi-Fi or Personal Hotspot address.")
        }

        var lines = ["at \(local.label)"]
        func note(_ line: String) {
            Log.network.note("direct: \(line)")
            lines.append(line)
        }

        let services: [String]
        do {
            services = try StikJIT.directServices(
                pairingFile: pairingURL, address: DirectRouteProbe.text(local.address),
                progress: note)
        } catch {
            note("failed: \(error.localizedDescription)")
            throw Failure(description: lines.joined(separator: "\n"))
        }

        note("RSD lists \(services.count) services")

        // The ones StikJIT connects to for JIT and the developer disk image, by name.
        for wanted in [
            "com.apple.internal.dt.remote.debugproxy",
            "com.apple.instruments.dtservicehub",
            "com.apple.mobile.lockdown.remote.trusted",
            "com.apple.mobile.mobile_image_mounter.shim.remote",
        ] {
            note("\(wanted): \(services.contains(wanted) ? "listed" : "not listed")")
        }
        return lines.joined(separator: "\n")
    }
}
