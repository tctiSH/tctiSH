//
//  StikJITConfiguration.swift
//  How tctiSH and its JIT helper reach the device through StikJIT.
//
//  Copyright © 2026 Ara Adkins.
//

import StikJIT

extension StikJIT.Configuration {
    /// StikJIT's defaults with RSD port discovery off.
    ///
    /// The loopback routes 10.7.0.1 back to this device, whose RSD listener is
    /// on 49152, so there is no port to discover.
    static let loopback = StikJIT.Configuration(automaticallyDiscoverRSDPort: false)

    /// Lockdown at `address`, this device's Wi-Fi or Personal Hotspot address,
    /// with no loopback; see `JitRoute`.
    static func direct(_ address: String) -> StikJIT.Configuration {
        StikJIT.Configuration(directAddress: address)
    }
}

extension JitRoute {
    /// How StikJIT is told to take the route.
    var configuration: StikJIT.Configuration {
        directAddress.map(StikJIT.Configuration.direct) ?? .loopback
    }
}
