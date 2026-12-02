// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Outcome of feeding a raw BLE notification chunk into an `ExternalControllerDriver`.
public struct ControllerDecodeResult: Sendable, Equatable {
    public var validFrames: Int
    public var droppedBytes: Int
    public var speedUpdated: Bool
    public var telemetryUpdated: Bool
    public var autoParamsUpdated: Bool
    public var protocolLabel: String?
    public var diagnosticMessage: String?

    public init(
        validFrames: Int = 0,
        droppedBytes: Int = 0,
        speedUpdated: Bool = false,
        telemetryUpdated: Bool = false,
        autoParamsUpdated: Bool = false,
        protocolLabel: String? = nil,
        diagnosticMessage: String? = nil
    ) {
        self.validFrames = validFrames
        self.droppedBytes = droppedBytes
        self.speedUpdated = speedUpdated
        self.telemetryUpdated = telemetryUpdated
        self.autoParamsUpdated = autoParamsUpdated
        self.protocolLabel = protocolLabel
        self.diagnosticMessage = diagnosticMessage
    }
}

/// Strictly read-only protocol driver boundary for external motor controllers.
/// Each supported controller brand (FarDriver, future Votol/VESC/Lingbo, etc.) implements
/// this interface without touching platform BLE transport, telemetry arbitration, or UI code.
public protocol ExternalControllerDriver: AnyObject {
    var kind: ExternalControllerKind { get }
    var bleProfile: ControllerBLEProfile { get }

    func reset()
    func matchesDiscoveredDevice(_ device: BLEDiscoveredDevice) -> Bool

    /// Parses incoming notification bytes into normalized telemetry and optional auto-read params.
    func ingestNotification(
        _ chunk: Data,
        into telemetry: inout ExternalControllerTelemetry,
        config: ExternalControllerConfig,
        now: Date,
        uptime: TimeInterval
    ) -> ControllerDecodeResult

    /// Recomputes derived speed/RPM metrics immediately when user edits wheel/pole/calibration config.
    func recomputeDerivedMetrics(
        into telemetry: inout ExternalControllerTelemetry,
        config: ExternalControllerConfig
    )

    /// Optional strictly read-only keepalive/poll packet (must NEVER modify controller parameters).
    func makeReadOnlyKeepaliveIfNeeded(
        uptime: TimeInterval,
        connectedAtUptime: TimeInterval,
        lastValidFrameUptime: TimeInterval?,
        lastKeepaliveUptime: TimeInterval?
    ) -> Data?
}

/// Central extensible registry for all external motor controller drivers.
public enum ExternalControllerRegistry {
    public static func makeDriver(for kind: ExternalControllerKind) -> ExternalControllerDriver {
        switch kind {
        case .fardriver:
            return FarDriverControllerDriver()
        }
    }

    public static func profile(for kind: ExternalControllerKind) -> ControllerBLEProfile {
        switch kind {
        case .fardriver:
            return FarDriverControllerDriver.bleProfileStatic
        }
    }

    public static func matchedKind(for device: BLEDiscoveredDevice) -> ExternalControllerKind? {
        for kind in ExternalControllerKind.allCases {
            let driver = makeDriver(for: kind)
            if driver.matchesDiscoveredDevice(device) {
                return kind
            }
        }
        return nil
    }

    public static var allCandidateServiceUUIDs: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for kind in ExternalControllerKind.allCases {
            for u in profile(for: kind).allCandidateServiceUUIDs {
                let norm = u.uppercased()
                if seen.insert(norm).inserted {
                    result.append(norm)
                }
            }
        }
        return result
    }
}
