//! Makes a Classic pairing record for a device connected via USB, used by
//! tctiSH's Direct Connect, and writes it to a file.
//!
//! Usage: `pairing-file OUTPUT [UDID]`. Without a UDID it pairs with the first
//! device on USB. The device asks whether to trust this computer, and the
//! record is written once that is answered. Wi-Fi connections to lockdown are
//! enabled too, if they were off, as Direct Connect needs them.

use std::{
    env, fs,
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::PathBuf,
    process::ExitCode,
};

use idevice::{
    IdeviceService,
    lockdown::LockdownClient,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
};

/// The name the device is told the host has.
const HOST_NAME: &str = "tctiSH";

/// The lockdown domain that holds whether the device accepts it over Wi-Fi.
const WIRELESS_DOMAIN: &str = "com.apple.mobile.wireless_lockdown";

#[tokio::main]
async fn main() -> ExitCode {
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("pairing-file: {message}");
            ExitCode::FAILURE
        }
    }
}

async fn run() -> Result<(), String> {
    let mut arguments = env::args().skip(1);
    let output = PathBuf::from(
        arguments
            .next()
            .ok_or("usage: pairing-file OUTPUT [UDID]")?,
    );
    let udid = arguments.next();

    let mut usbmuxd = UsbmuxdConnection::default()
        .await
        .map_err(|error| format!("couldn't reach usbmuxd: {error:?}"))?;
    // Over USB only: lockdownd won't pair over the network.
    let devices = usbmuxd
        .get_devices()
        .await
        .map_err(|error| format!("couldn't list devices: {error:?}"))?;
    let device = devices
        .iter()
        .find(|device| {
            device.connection_type == Connection::Usb
                && udid.as_ref().is_none_or(|udid| device.udid == *udid)
        })
        .ok_or_else(|| {
            let seen = devices
                .iter()
                .map(|device| format!("{} ({:?})", device.udid, device.connection_type))
                .collect::<Vec<_>>();
            let wanted = udid.as_deref().unwrap_or("a device");
            format!(
                "{wanted} isn't connected over USB; usbmuxd sees {}",
                if seen.is_empty() {
                    "none".to_string()
                } else {
                    seen.join(", ")
                }
            )
        })?;

    let provider = device.to_provider(UsbmuxdAddr::default(), "tctiSH-pairing-file");
    let mut lockdown = LockdownClient::connect(&provider)
        .await
        .map_err(|error| format!("couldn't reach lockdown: {error:?}"))?;

    let host_id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let system_buid = usbmuxd
        .get_buid()
        .await
        .map_err(|error| format!("couldn't read this Mac's BUID: {error:?}"))?;

    eprintln!(
        "Pairing with {}. Unlock it and tap Trust when it asks.",
        device.udid
    );
    let mut record = lockdown
        .pair(host_id, system_buid, Some(HOST_NAME))
        .await
        .map_err(|error| format!("pairing failed: {error:?}"))?;

    // A record that can't start a session is no use to tctiSH either.
    lockdown
        .start_session(&record)
        .await
        .map_err(|error| format!("the new record didn't start a session: {error:?}"))?;

    // lockdownd turns away network connections, Direct Connect's included, unless Wi-Fi connections
    // are enabled: what "Show this device when on Wi-Fi" in Finder turns on.
    let enabled = lockdown
        .get_value(Some("EnableWifiConnections"), Some(WIRELESS_DOMAIN))
        .await
        .ok()
        .and_then(|value| value.as_boolean())
        .unwrap_or(false);
    if !enabled {
        lockdown
            .set_value("EnableWifiConnections", true.into(), Some(WIRELESS_DOMAIN))
            .await
            .map_err(|error| format!("couldn't enable Wi-Fi connections: {error:?}"))?;
        eprintln!("Enabled Wi-Fi connections to lockdown, which were off.");
    }

    record.udid = Some(device.udid.clone());
    let bytes = record
        .serialize()
        .map_err(|error| format!("couldn't serialize the record: {error:?}"))?;

    // For this user's eyes only, as the record holds a private key. The mode applies only to a file
    // being created.
    if let Some(directory) = output.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(directory)
            .map_err(|error| format!("couldn't make {}: {error}", directory.display()))?;
    }

    let _ = fs::remove_file(&output);
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&output)
        .and_then(|mut file| file.write_all(&bytes))
        .map_err(|error| format!("couldn't write {}: {error}", output.display()))?;

    println!("{}", output.display());
    Ok(())
}
