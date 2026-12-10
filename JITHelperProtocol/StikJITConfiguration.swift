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
}
