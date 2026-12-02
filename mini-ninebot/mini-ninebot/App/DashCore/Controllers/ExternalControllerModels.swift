// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Supported external motor controller families (extensible registry).
/// Adding a new controller (e.g. Votol, VESC, Lingbo) only requires registering a new
/// `ExternalControllerDriver` implementation in `ExternalControllerRegistry`.
public enum ExternalControllerKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case fardriver = "fardriver"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fardriver: return "远驱控制器"
        }
    }

    public var shortBadge: String {
        switch self {
        case .fardriver: return "远驱蓝牙"
        }
    }

    public var subtitle: String {
        switch self {
        case .fardriver: return "支持主流远驱型号实时车速、功率、电压与参数自动读取"
        }
    }

    public var supportsAutoReadParams: Bool {
        switch self {
        case .fardriver: return true
        }
    }
}

/// Common wheel/tire circumference presets for quick setup (in meters).
public enum ExternalControllerWheelPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case inch10 = "10"
    case inch12 = "12"
    case inch14 = "14"
    case inch16 = "16"
    case inch17 = "17"

    public var id: String { rawValue }

    public var displayName: String {
        "\(rawValue) 寸"
    }

    public var circumferenceMeters: Double {
        switch self {
        case .inch10: return 1.31
        case .inch12: return 1.42
        case .inch14: return 1.57
        case .inch16: return 1.73
        case .inch17: return 1.82
        }
    }

    public static func matching(circumferenceMeters: Double) -> ExternalControllerWheelPreset? {
        allCases.first { abs($0.circumferenceMeters - circumferenceMeters) < 0.015 }
    }
}

/// Connection lifecycle state for an independent external motor controller BLE link.
public enum ExternalControllerConnectionState: Equatable, Sendable {
    case disconnected
    case scanning
    case connecting
    case connected(deviceName: String)
    case reconnecting(attempt: Int, reason: String)
    case error(message: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isActive: Bool {
        switch self {
        case .scanning, .connecting, .connected, .reconnecting:
            return true
        case .disconnected, .error:
            return false
        }
    }

    /// Plain user-facing connection status (no internal protocol/UUID jargon).
    public var statusText: String {
        switch self {
        case .disconnected: return "未连接"
        case .scanning: return "正在搜索附近控制器…"
        case .connecting: return "正在连接控制器…"
        case .connected(let name): return name.isEmpty ? "已连接" : "已连接（\(name)）"
        case .reconnecting(let attempt, let reason): return "重连中（第 \(attempt) 次：\(reason)）"
        case .error(let message): return message
        }
    }
}

/// Read-only parameters automatically extracted from the controller's live broadcast frames.
public struct ExternalControllerAutoParams: Codable, Sendable, Equatable {
    public var controllerModel: String?
    public var motorPolePairs: Int?
    public var wheelCircumferenceMeters: Double?
    public var tireSpecText: String?
    public var gearRatio: Double?
    public var ratedVoltageVolts: Double?
    public var maxLineCurrentAmps: Double?
    public var ratedBatteryCapacityAh: Double?
    public var firmwareVersion: String?

    public init(
        controllerModel: String? = nil,
        motorPolePairs: Int? = nil,
        wheelCircumferenceMeters: Double? = nil,
        tireSpecText: String? = nil,
        gearRatio: Double? = nil,
        ratedVoltageVolts: Double? = nil,
        maxLineCurrentAmps: Double? = nil,
        ratedBatteryCapacityAh: Double? = nil,
        firmwareVersion: String? = nil
    ) {
        self.controllerModel = controllerModel
        self.motorPolePairs = motorPolePairs
        self.wheelCircumferenceMeters = wheelCircumferenceMeters
        self.tireSpecText = tireSpecText
        self.gearRatio = gearRatio
        self.ratedVoltageVolts = ratedVoltageVolts
        self.maxLineCurrentAmps = maxLineCurrentAmps
        self.ratedBatteryCapacityAh = ratedBatteryCapacityAh
        self.firmwareVersion = firmwareVersion
    }

    public var hasAnyValue: Bool {
        controllerModel != nil
            || motorPolePairs != nil
            || wheelCircumferenceMeters != nil
            || gearRatio != nil
            || ratedVoltageVolts != nil
            || maxLineCurrentAmps != nil
            || ratedBatteryCapacityAh != nil
    }

    public func merged(with newer: ExternalControllerAutoParams) -> ExternalControllerAutoParams {
        ExternalControllerAutoParams(
            controllerModel: newer.controllerModel ?? controllerModel,
            motorPolePairs: newer.motorPolePairs ?? motorPolePairs,
            wheelCircumferenceMeters: newer.wheelCircumferenceMeters ?? wheelCircumferenceMeters,
            tireSpecText: newer.tireSpecText ?? tireSpecText,
            gearRatio: newer.gearRatio ?? gearRatio,
            ratedVoltageVolts: newer.ratedVoltageVolts ?? ratedVoltageVolts,
            maxLineCurrentAmps: newer.maxLineCurrentAmps ?? maxLineCurrentAmps,
            ratedBatteryCapacityAh: newer.ratedBatteryCapacityAh ?? ratedBatteryCapacityAh,
            firmwareVersion: newer.firmwareVersion ?? firmwareVersion
        )
    }

    /// Plain user-facing summary of auto-read controller parameters.
    public var userSummaryText: String {
        var parts: [String] = []
        if let model = controllerModel, !model.isEmpty {
            parts.append(model)
        }
        if let poles = motorPolePairs {
            parts.append("\(poles) 极对")
        }
        if let circ = wheelCircumferenceMeters {
            if let spec = tireSpecText, !spec.isEmpty {
                parts.append(String(format: "轮胎 %@ (%.2f m)", spec, circ))
            } else {
                parts.append(String(format: "轮周长 %.2f m", circ))
            }
        }
        if let ratio = gearRatio, abs(ratio - 1.0) >= 0.05 {
            parts.append(String(format: "传动比 %.2f", ratio))
        }
        if let v = ratedVoltageVolts {
            parts.append(String(format: "%.0fV", v))
        }
        return parts.joined(separator: " · ")
    }
}

/// Persisted user configuration for the independent external controller BLE link.
public struct ExternalControllerConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var kind: ExternalControllerKind
    public var deviceNameHint: String
    public var preferredDeviceID: String?
    public var useControllerSpeed: Bool
    public var imuLeadCompensationEnabled: Bool
    public var autoConnectOnStream: Bool
    public var autoSyncParamsOnConnect: Bool
    public var manualOverridePolePairs: Bool
    public var manualOverrideWheelCircumference: Bool
    public var manualOverrideGearRatio: Bool
    public var wheelCircumferenceMeters: Double
    public var motorPolePairs: Int
    public var gearRatio: Double
    public var speedCalibrationFactor: Double
    public var lastAutoSyncedSummary: String?

    public static let `default` = ExternalControllerConfig()

    public init(
        enabled: Bool = false,
        kind: ExternalControllerKind = .fardriver,
        deviceNameHint: String = "",
        preferredDeviceID: String? = nil,
        useControllerSpeed: Bool = true,
        imuLeadCompensationEnabled: Bool = false,
        autoConnectOnStream: Bool = true,
        autoSyncParamsOnConnect: Bool = true,
        manualOverridePolePairs: Bool = false,
        manualOverrideWheelCircumference: Bool = false,
        manualOverrideGearRatio: Bool = false,
        wheelCircumferenceMeters: Double = 1.42,
        motorPolePairs: Int = 20,
        gearRatio: Double = 1.0,
        speedCalibrationFactor: Double = 1.0,
        lastAutoSyncedSummary: String? = nil
    ) {
        self.enabled = enabled
        self.kind = kind
        self.deviceNameHint = deviceNameHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedID = preferredDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferredDeviceID = (cleanedID?.isEmpty == false) ? cleanedID : nil
        self.useControllerSpeed = useControllerSpeed
        self.imuLeadCompensationEnabled = imuLeadCompensationEnabled
        self.autoConnectOnStream = autoConnectOnStream
        self.autoSyncParamsOnConnect = autoSyncParamsOnConnect
        self.manualOverridePolePairs = manualOverridePolePairs
        self.manualOverrideWheelCircumference = manualOverrideWheelCircumference
        self.manualOverrideGearRatio = manualOverrideGearRatio
        self.wheelCircumferenceMeters = min(max(wheelCircumferenceMeters, 0.50), 3.00)
        self.motorPolePairs = min(max(motorPolePairs, 1), 64)
        self.gearRatio = min(max(gearRatio, 0.2), 20.0)
        self.speedCalibrationFactor = min(max(speedCalibrationFactor, 0.70), 1.30)
        let cleanedSummary = lastAutoSyncedSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastAutoSyncedSummary = (cleanedSummary?.isEmpty == false) ? cleanedSummary : nil
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, kind, deviceNameHint, preferredDeviceID, useControllerSpeed,
             imuLeadCompensationEnabled, autoConnectOnStream, autoSyncParamsOnConnect,
             manualOverridePolePairs, manualOverrideWheelCircumference, manualOverrideGearRatio,
             wheelCircumferenceMeters, motorPolePairs, gearRatio, speedCalibrationFactor,
             lastAutoSyncedSummary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            kind: try c.decodeIfPresent(ExternalControllerKind.self, forKey: .kind) ?? .fardriver,
            deviceNameHint: try c.decodeIfPresent(String.self, forKey: .deviceNameHint) ?? "",
            preferredDeviceID: try c.decodeIfPresent(String.self, forKey: .preferredDeviceID),
            useControllerSpeed: try c.decodeIfPresent(Bool.self, forKey: .useControllerSpeed) ?? true,
            imuLeadCompensationEnabled: try c.decodeIfPresent(Bool.self, forKey: .imuLeadCompensationEnabled) ?? false,
            autoConnectOnStream: try c.decodeIfPresent(Bool.self, forKey: .autoConnectOnStream) ?? true,
            autoSyncParamsOnConnect: try c.decodeIfPresent(Bool.self, forKey: .autoSyncParamsOnConnect) ?? true,
            manualOverridePolePairs: try c.decodeIfPresent(Bool.self, forKey: .manualOverridePolePairs) ?? false,
            manualOverrideWheelCircumference: try c.decodeIfPresent(Bool.self, forKey: .manualOverrideWheelCircumference) ?? false,
            manualOverrideGearRatio: try c.decodeIfPresent(Bool.self, forKey: .manualOverrideGearRatio) ?? false,
            wheelCircumferenceMeters: try c.decodeIfPresent(Double.self, forKey: .wheelCircumferenceMeters) ?? 1.42,
            motorPolePairs: try c.decodeIfPresent(Int.self, forKey: .motorPolePairs) ?? 20,
            gearRatio: try c.decodeIfPresent(Double.self, forKey: .gearRatio) ?? 1.0,
            speedCalibrationFactor: try c.decodeIfPresent(Double.self, forKey: .speedCalibrationFactor) ?? 1.0,
            lastAutoSyncedSummary: try c.decodeIfPresent(String.self, forKey: .lastAutoSyncedSummary)
        )
    }

    public var isDeviceConfigured: Bool {
        !deviceNameHint.isEmpty || preferredDeviceID != nil
    }

    public func normalized() -> ExternalControllerConfig {
        ExternalControllerConfig(
            enabled: enabled,
            kind: kind,
            deviceNameHint: deviceNameHint,
            preferredDeviceID: preferredDeviceID,
            useControllerSpeed: useControllerSpeed,
            imuLeadCompensationEnabled: imuLeadCompensationEnabled,
            autoConnectOnStream: autoConnectOnStream,
            autoSyncParamsOnConnect: autoSyncParamsOnConnect,
            manualOverridePolePairs: manualOverridePolePairs,
            manualOverrideWheelCircumference: manualOverrideWheelCircumference,
            manualOverrideGearRatio: manualOverrideGearRatio,
            wheelCircumferenceMeters: wheelCircumferenceMeters,
            motorPolePairs: motorPolePairs,
            gearRatio: gearRatio,
            speedCalibrationFactor: speedCalibrationFactor,
            lastAutoSyncedSummary: lastAutoSyncedSummary
        )
    }

    /// Applies auto-read controller parameters into this config while respecting manual user overrides
    /// unless `forceOverwriteManual == true` (triggered by user tapping "重新读取控制器参数").
    public func applyingAutoParams(
        _ params: ExternalControllerAutoParams,
        forceOverwriteManual: Bool = false
    ) -> (updated: ExternalControllerConfig, changedFields: [String]) {
        guard forceOverwriteManual || autoSyncParamsOnConnect else {
            return (self, [])
        }
        var next = self
        var changed: [String] = []

        if let poles = params.motorPolePairs, poles >= 2, poles <= 64 {
            if forceOverwriteManual || !next.manualOverridePolePairs {
                if next.motorPolePairs != poles {
                    next.motorPolePairs = poles
                    changed.append("极对数=\(poles)")
                }
                if forceOverwriteManual {
                    next.manualOverridePolePairs = false
                }
            }
        }

        if let circ = params.wheelCircumferenceMeters, circ >= 0.60, circ <= 2.60 {
            if forceOverwriteManual || !next.manualOverrideWheelCircumference {
                let rounded = (circ * 100.0).rounded() / 100.0
                if abs(next.wheelCircumferenceMeters - rounded) >= 0.005 {
                    next.wheelCircumferenceMeters = rounded
                    changed.append(String(format: "轮周长=%.2fm", rounded))
                }
                if forceOverwriteManual {
                    next.manualOverrideWheelCircumference = false
                }
            }
        }

        if let ratio = params.gearRatio, ratio >= 0.5, ratio <= 15.0 {
            if forceOverwriteManual || !next.manualOverrideGearRatio {
                let rounded = (ratio * 100.0).rounded() / 100.0
                if abs(next.gearRatio - rounded) >= 0.01 {
                    next.gearRatio = rounded
                    changed.append(String(format: "传动比=%.2f", rounded))
                }
                if forceOverwriteManual {
                    next.manualOverrideGearRatio = false
                }
            }
        }

        let summary = params.userSummaryText
        if !summary.isEmpty && next.lastAutoSyncedSummary != summary {
            next.lastAutoSyncedSummary = summary
        }

        return (next.normalized(), changed)
    }
}

/// Unified normalized live telemetry emitted by any external motor controller driver.
public struct ExternalControllerTelemetry: Sendable, Equatable {
    public var speedKmh: Double?
    public var motorRpm: Double?
    public var rawRpm: Int?
    public var powerWatts: Double?
    public var peakPowerWatts: Double = 0
    public var peakRegenWatts: Double = 0
    public var packVoltageVolts: Double?
    public var lineCurrentAmps: Double?
    public var phaseACurrentAmps: Double?
    public var phaseCCurrentAmps: Double?
    public var batteryPercent: Int?
    public var controllerTempC: Int?
    public var motorTempC: Int?
    public var gear: Int?
    public var brakeActive: Bool?
    public var faultFlags: UInt16?

    public var tripDistanceKm: Double = 0
    public var tripMaxSpeedKmh: Double = 0
    public var tripAvgSpeedKmh: Double = 0
    public var tripDurationSec: TimeInterval = 0

    public var lastSpeedUpdatedAt: Date?
    public var lastSpeedUpdatedUptime: TimeInterval?
    public var lastUpdatedAt: Date?
    public var detectedProtocolLabel: String?
    public var autoParams = ExternalControllerAutoParams()

    public init() {}

    /// Clears instantaneous live fields on disconnect while preserving trip peaks/distance until reset.
    public mutating func clearLiveReadings() {
        speedKmh = nil
        motorRpm = nil
        rawRpm = nil
        powerWatts = nil
        packVoltageVolts = nil
        lineCurrentAmps = nil
        phaseACurrentAmps = nil
        phaseCCurrentAmps = nil
        batteryPercent = nil
        controllerTempC = nil
        motorTempC = nil
        gear = nil
        brakeActive = nil
        faultFlags = nil
        lastSpeedUpdatedAt = nil
        lastSpeedUpdatedUptime = nil
    }

    public mutating func resetTripAndPeaks() {
        peakPowerWatts = 0
        peakRegenWatts = 0
        tripDistanceKm = 0
        tripMaxSpeedKmh = 0
        tripAvgSpeedKmh = 0
        tripDurationSec = 0
    }
}

/// Declarative GATT discovery profile provided by each `ExternalControllerDriver`.
public struct ControllerBLEProfile: Sendable, Equatable {
    public let preferredServiceUUIDs: [String]
    public let fallbackServiceUUIDs: [String]
    public let preferredNotifyUUIDs: [String]
    public let preferredWriteUUIDs: [String]
    public let nameHintPrefixes: [String]
    public let skipMtuRequest: Bool
    public let usesRandomAddressPerBoot: Bool
    public let allowAnyNotifyCharacteristicFallback: Bool

    public init(
        preferredServiceUUIDs: [String],
        fallbackServiceUUIDs: [String] = [],
        preferredNotifyUUIDs: [String],
        preferredWriteUUIDs: [String] = [],
        nameHintPrefixes: [String] = [],
        skipMtuRequest: Bool = true,
        usesRandomAddressPerBoot: Bool = true,
        allowAnyNotifyCharacteristicFallback: Bool = true
    ) {
        self.preferredServiceUUIDs = preferredServiceUUIDs
        self.fallbackServiceUUIDs = fallbackServiceUUIDs
        self.preferredNotifyUUIDs = preferredNotifyUUIDs
        self.preferredWriteUUIDs = preferredWriteUUIDs
        self.nameHintPrefixes = nameHintPrefixes
        self.skipMtuRequest = skipMtuRequest
        self.usesRandomAddressPerBoot = usesRandomAddressPerBoot
        self.allowAnyNotifyCharacteristicFallback = allowAnyNotifyCharacteristicFallback
    }

    public var allCandidateServiceUUIDs: [String] {
        preferredServiceUUIDs + fallbackServiceUUIDs
    }
}

/// Independent BLE transport channel dedicated to the external motor controller so it can
/// stay connected simultaneously alongside Ninebot's primary NUS BLE channel and Xiaoha scanner.
public protocol ControllerBLETransport: AnyObject {
    var adapterState: BLEAdapterState { get }
    var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)? { get set }
    var onConnected: ((String, String) -> Void)? { get set } // (deviceName, deviceID)
    var onDisconnected: ((String?) -> Void)? { get set }
    var onNotification: ((Data) -> Void)? { get set }
    var onLog: ((String) -> Void)? { get set }

    func startScan()
    func stopScan()
    func connect(deviceID: String?, nameHint: String, profile: ControllerBLEProfile)
    func disconnect()
    func writeWithoutResponse(_ data: Data)
}

/// Deterministic offline mock transport for unit-testing any `ExternalControllerDriver` & client.
public final class MockControllerBLETransport: ControllerBLETransport {
    public var adapterState: BLEAdapterState = .poweredOn
    public var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)?
    public var onConnected: ((String, String) -> Void)?
    public var onDisconnected: ((String?) -> Void)?
    public var onNotification: ((Data) -> Void)?
    public var onLog: ((String) -> Void)?

    private let lock = NSLock()
    public private(set) var writtenFrames: [Data] = []
    public private(set) var connectCount: Int = 0
    public private(set) var disconnectCount: Int = 0
    public private(set) var isConnected: Bool = false
    public private(set) var lastConnectedProfile: ControllerBLEProfile?
    public private(set) var lastConnectedNameHint: String?
    public var simulatedDeviceName: String = "YuanQuFOC680"
    public var simulatedDeviceID: String = "MOCK-FD-680"
    public var onWriteHook: ((Data) -> Void)?

    public init() {}

    public func startScan() {}
    public func stopScan() {}

    public func connect(deviceID: String?, nameHint: String, profile: ControllerBLEProfile) {
        let (devName, devID): (String, String) = lock.withLock {
            connectCount += 1
            isConnected = true
            lastConnectedProfile = profile
            lastConnectedNameHint = nameHint
            return (nameHint.isEmpty ? simulatedDeviceName : nameHint, deviceID ?? simulatedDeviceID)
        }
        onConnected?(devName, devID)
    }

    public func disconnect() {
        let wasConnected: Bool = lock.withLock {
            let prev = isConnected
            isConnected = false
            disconnectCount += 1
            return prev
        }
        if wasConnected {
            onDisconnected?("主动断开")
        }
    }

    public func writeWithoutResponse(_ data: Data) {
        lock.withLock { writtenFrames.append(data) }
        onWriteHook?(data)
    }

    public func simulateNotification(_ chunk: Data) {
        onNotification?(chunk)
    }

    public func simulateUnexpectedDisconnect(reason: String = "模拟控制器断链") {
        lock.withLock { isConnected = false }
        onDisconnected?(reason)
    }

    public func clearRecordedWrites() {
        lock.withLock { writtenFrames.removeAll() }
    }
}
