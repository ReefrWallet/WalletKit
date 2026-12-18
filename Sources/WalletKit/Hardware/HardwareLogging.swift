//
//  HardwareLogging.swift
//  WalletKit
//
//  Created by Andrey Yurkevich on 13/11/2026.
//  Copyright © 2026 Reefr Wallet. All rights reserved.
//

import os
import WalletKitRust

/// Opt-in diagnostics from the hardware wallet code, logged to the unified log
/// (subsystem `xyz.reefr.walletkit`, category `Hardware`).
public enum HardwareLogging {
    /// Starts or stops logging hardware diagnostics. Off by default.
    public static func setEnabled(_ enabled: Bool) {
        setHardwareLogger(logger: enabled ? HardwareLoggerBridge() : nil)
    }
}

private final class HardwareLoggerBridge: HardwareLoggerFfi {
    private static let logger = Logger(subsystem: "xyz.reefr.walletkit", category: "Hardware")

    func log(message: String) {
        Self.logger.debug("\(message, privacy: .public)")
    }
}
