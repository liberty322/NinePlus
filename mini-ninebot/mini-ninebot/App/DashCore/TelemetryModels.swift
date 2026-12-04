// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Active primary speed/telemetry source feeding the dashboard.
public enum TelemetrySource: String, Codable, Sendable {
    case demo = "demo"
    case gpsIMU = "gps_imu"
    case vehicleBLE = "vehicle_ble"
    case externalController = "external_controller"

    public var isDirectBLE: Bool {
        self == .vehicleBLE || self == .externalController
    }

    public var shortLabel: String {
        switch self {
        case .demo: return "模拟"
        case .gpsIMU: return "GPS"
        case .vehicleBLE: return "BLE"
        case .externalController: return "外控"
        }
    }
}

/// Distribution source tier of a registered `DashboardTheme`.
public enum ThemeTier: String, CaseIterable, Codable, Sendable {
    case official = "official"
    case community = "community"

    public var displayName: String {
        switch self {
        case .official: return "官方内置"
        case .community: return "社区主题"
        }
    }

    public var shortBadge: String {
        switch self {
        case .official: return "官方"
        case .community: return "社区"
        }
    }
}

/// Visual style or primary purpose tags declared by a `DashboardTheme` for gallery filtering.
public enum ThemeStyleTag: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case racing = "racing"
    case mechanical = "mechanical"
    case scifi = "scifi"
    case minimal = "minimal"
    case pixel = "pixel"
    case navigation = "navigation"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .racing: return "竞速"
        case .mechanical: return "机械"
        case .scifi: return "科幻"
        case .minimal: return "极简"
        case .pixel: return "像素"
        case .navigation: return "导航"
        }
    }
}

/// Extensible vehicle dashboard brand identifiers for explicit theme compatibility declarations.
public enum DashboardBrand: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case ninebot = "ninebot"
    case zeeho = "zeeho"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ninebot: return "九号"
        case .zeeho: return "极核"
        }
    }

    /// Whether the current app release ships direct hardware casting transport for this brand.
    public var isCastingSupported: Bool {
        switch self {
        case .ninebot: return true
        case .zeeho: return true
        }
    }

    /// User-facing badge label that distinguishes live-supported brands from pre-adapted responsive targets.
    public var badgeLabel: String {
        isCastingSupported ? displayName : "\(displayName)（预适配）"
    }
}

/// Extensible physical screen size classes for explicit theme compatibility declarations.
public enum DashboardScreenSize: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case fourThreeInch = "4.3inch"
    case fiveInch = "5inch"
    case sixTwoInch = "6.2inch"
    case sevenInch = "7inch"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fourThreeInch: return "4.3 寸"
        case .fiveInch: return "5 寸"
        case .sixTwoInch: return "6.2 寸"
        case .sevenInch: return "7 寸"
        }
    }

    public var shortLabel: String {
        switch self {
        case .fourThreeInch: return "4.3\""
        case .fiveInch: return "5\""
        case .sixTwoInch: return "6.2\""
        case .sevenInch: return "7\""
        }
    }
}

/// Explicit brand & screen-size compatibility matrix advertised by each `DashboardTheme`.
public struct ThemeCompatibility: Equatable, Sendable {
    public let brands: [DashboardBrand]
    public let screens: [DashboardScreenSize]
    public let supportsAllBrands: Bool
    public let supportsAllScreens: Bool

    public init(
        brands: [DashboardBrand] = DashboardBrand.allCases,
        screens: [DashboardScreenSize] = DashboardScreenSize.allCases,
        supportsAllBrands: Bool = true,
        supportsAllScreens: Bool = true
    ) {
        self.brands = brands
        self.screens = screens
        self.supportsAllBrands = supportsAllBrands
        self.supportsAllScreens = supportsAllScreens
    }

    public func supports(brand: DashboardBrand) -> Bool {
        supportsAllBrands || brands.contains(brand)
    }

    public func supports(screen: DashboardScreenSize) -> Bool {
        supportsAllScreens || screens.contains(screen)
    }

    public func supports(model: NinebotDashboardModel) -> Bool {
        supports(brand: model.brand) && supports(screen: model.screenSize)
    }

    public var compactBrandsSummary: String {
        if supportsAllBrands {
            return "全品牌（\(DashboardBrand.allCases.map(\.displayName).joined(separator: "/"))等）"
        }
        return brands.map(\.badgeLabel).joined(separator: " · ")
    }

    public var compactScreensSummary: String {
        let list = screens.map(\.shortLabel).joined(separator: " / ")
        return supportsAllScreens ? "\(list) 全尺寸" : list
    }
}

/// Declarative runtime capabilities advertised by each `DashboardTheme`.
/// Host controllers, tile fetchers, and frame gates inspect this contract instead of hardcoding theme IDs.
public struct ThemeCapabilities: Equatable, Sendable {
    /// Built on `ReactiveThemeCore` + `ReactiveLayout`: renders natively at any `DashScreenProfile` resolution & keepout topology.
    public let isReactiveLayout: Bool
    /// Dynamically mounts a navigation viewport in-place when a route is active, without forcing a theme switch.
    public let supportsNavigation: Bool
    /// Consumes `__nav_map_backdrop` dark street map tiles when navigating in map mode.
    public let usesMapBackdrop: Bool
    /// Keeps a smooth ~12 FPS ambient cadence when parked instead of throttling to 2 FPS.
    public let isContinuousDynamic: Bool

    public init(
        isReactiveLayout: Bool = false,
        supportsNavigation: Bool = false,
        usesMapBackdrop: Bool = false,
        isContinuousDynamic: Bool = false
    ) {
        self.isReactiveLayout = isReactiveLayout
        self.supportsNavigation = supportsNavigation
        self.usesMapBackdrop = usesMapBackdrop
        self.isContinuousDynamic = isContinuousDynamic
    }
}

// NOTE: `DashboardTheme` and `dispatchRegisteredTheme(...)` are auto-generated in
// `Sources/NinebotDashCore/GeneratedThemeRegistry.swift` by `Tools/sync_themes.py`.

/// Factory Ninebot TPMS (`0x04:0x8A`, 10-byte M5 P layout) front/rear tire pressure & temperature snapshot.
public struct TirePressureReading: Equatable, Codable, Sendable {
    public static let payloadLength: Int = 10
    public static let samplePreview = TirePressureReading(
        frontPressureBar: 2.4,
        frontTemperatureC: 25.0,
        rearPressureBar: 2.6,
        rearTemperatureC: 30.0,
        isSamplePreview: true
    )

    public var frontPressureBar: Double?
    public var frontTemperatureC: Double?
    public var rearPressureBar: Double?
    public var rearTemperatureC: Double?
    public var isSamplePreview: Bool

    public init(
        frontPressureBar: Double? = nil,
        frontTemperatureC: Double? = nil,
        rearPressureBar: Double? = nil,
        rearTemperatureC: Double? = nil,
        isSamplePreview: Bool = false
    ) {
        self.frontPressureBar = frontPressureBar
        self.frontTemperatureC = frontTemperatureC
        self.rearPressureBar = rearPressureBar
        self.rearTemperatureC = rearTemperatureC
        self.isSamplePreview = isSamplePreview
    }

    public var hasSamples: Bool {
        frontPressureBar != nil || frontTemperatureC != nil ||
        rearPressureBar != nil || rearTemperatureC != nil
    }

    /// Decodes a 10-byte `rTirePressureRealTimeInfo` payload from BLE board `0x04` register `0x8A`.
    /// Each word stores rear in the low byte and front in the high byte; `0` means no sensor sample.
    public static func decode(_ data: Data) -> TirePressureReading? {
        guard data.count >= payloadLength else { return nil }
        let b = Array(data.prefix(6))
        func sample(_ idx: Int) -> Double? {
            b[idx] == 0 ? nil : Double(b[idx])
        }
        return TirePressureReading(
            frontPressureBar: sample(3).map { $0 / 50.0 },
            frontTemperatureC: sample(5).map { $0 - 40.0 },
            rearPressureBar: sample(2).map { $0 / 50.0 },
            rearTemperatureC: sample(4).map { $0 - 40.0 },
            isSamplePreview: false
        )
    }
}

/// Range register preference on authenticated Ninebot V2 vehicles (`0x25` standard vs `0xAF` precise).
public enum NinebotRangeMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case standard = "standard"
    case precise = "precise"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: return "常规续航 (0x25)"
        case .precise: return "精准续航 (0xAF)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .standard: return "常规"
        case .precise: return "精准"
        }
    }
}

/// Amap weather + rain alert (Spec §5.2). Empty (`hasData == false`, `rainAlert == 0`) until the rider
/// has an Amap Key and a GPS fix. Exact twin of Kotlin `WeatherReading`.
///
/// - `rainAlert`: 0 = none, 1 = rain expected later today, 2 = raining now.
/// - `alertSinceSec`: `snapshotClockSec` value when the current alert level/wording first appeared.
public struct WeatherReading: Equatable, Sendable {
    public static let alertNone: Int = 0
    public static let alertRainLater: Int = 1
    public static let alertRainingNow: Int = 2

    public var conditionText: String
    public var temperatureC: Double?
    public var rainAlert: Int
    public var alertText: String
    public var alertSinceSec: Double

    public init(
        conditionText: String = "",
        temperatureC: Double? = nil,
        rainAlert: Int = 0,
        alertText: String = "",
        alertSinceSec: Double = 0
    ) {
        self.conditionText = conditionText
        self.temperatureC = temperatureC
        self.rainAlert = rainAlert
        self.alertText = alertText
        self.alertSinceSec = alertSinceSec
    }

    public var hasData: Bool {
        !conditionText.isEmpty || temperatureC != nil
    }

    /// Keep in sync with `weatherBannerShowSec` / `weatherBannerRepeatSec` (Spec §3.4).
    public static let bannerShowSec: Double = 12.0
    public static let bannerRepeatSec: Double = 600.0

    /// True while the shared rain banner is on screen or fading (same window as
    /// `weatherAlertBannerAlpha`), so the frame gate keeps a smooth cadence at a standstill.
    /// `clockSec` is the snapshot clock (`timeIntervalSinceReferenceDate` on iOS).
    public func bannerActive(clockSec: Double) -> Bool {
        if rainAlert <= 0 || alertSinceSec <= 0 || alertText.isEmpty { return false }
        let age = clockSec - alertSinceSec
        if age < 0 { return false }
        return age.truncatingRemainder(dividingBy: WeatherReading.bannerRepeatSec) < WeatherReading.bannerShowSec + 0.5
    }
}

/// Live Nitro Boost (`氮气模式`) state carried in `TelemetrySnapshot` (exact twin of Kotlin `NitroReading`).
///
/// Mirrors the official 3-state progress semantics (`isOpen == false` -> disabled gray;
/// `isOpen && (isActive || levelPercent >= 99.5)` -> surge/full highlight; else -> accumulation)
/// while `isActive` drives the global frameless purple shuttle + dual side strobe overlay.
public struct NitroReading: Equatable, Sendable {
    public var isEnabled: Bool
    public var hasTank: Bool
    public var isOpen: Bool
    public var isActive: Bool
    public var levelPercent: Double
    public var intensity: Double
    public var isFactorySource: Bool
    public var colorId: String

    public init(
        isEnabled: Bool = false,
        hasTank: Bool = false,
        isOpen: Bool = false,
        isActive: Bool = false,
        levelPercent: Double = 0,
        intensity: Double = 0,
        isFactorySource: Bool = false,
        colorId: String = "purple"
    ) {
        self.isEnabled = isEnabled
        self.hasTank = hasTank
        self.isOpen = isOpen
        self.isActive = isActive
        self.levelPercent = levelPercent
        self.intensity = intensity
        self.isFactorySource = isFactorySource
        self.colorId = colorId
    }
}

/// Immutable telemetry frame consumed by the offscreen renderer.
public struct TelemetrySnapshot: Sendable {
    public var speedKmh: Double
    public var maxSpeedKmh: Double
    public var avgSpeedKmh: Double
    public var tripDistanceKm: Double
    public var tripDurationSec: TimeInterval
    public var altitudeMeters: Double
    public var headingDegrees: Double
    public var gpsAccuracyMeters: Double
    public var hasGPSFix: Bool

    /// Positive = accelerating, negative = braking, roughly in [-1.0, +1.0] g.
    public var longitudinalG: Double

    /// Optional live vehicle BLE / Xiaoha / voltage-estimated battery telemetry (nil degrades cleanly to `--`).
    public var telemetrySource: TelemetrySource
    public var vehiclePowerWatts: Double?
    public var peakPowerWatts: Double
    public var peakRegenWatts: Double
    public var vehicleBatteryPercent: Int?
    public var vehicleBatteryVoltage: Double?
    public var batterySourceKind: BatterySourceKind
    public var batteryNominalVoltage: Int?
    public var batteryIsEstimated: Bool
    public var vehicleRangeKm: Double?
    public var vehicleMainPowerOn: Bool?
    public var bleConnected: Bool

    /// Phone battery [0, 1], or -1 if unknown.
    public var batteryLevel: Double
    public var isCharging: Bool

    /// Recent speed history (km/h), oldest -> newest, up to 60 points.
    public var speedHistory: [Double]

    /// Timestamp rendered as HH:mm:ss or HH:mm.
    public var timestamp: Date

    /// Whether generated by the built-in ride simulator.
    public var isSimulated: Bool

    /// Streamer status shown subtly on status bar.
    public var dashboardConnected: Bool

    /// Speed scale ceiling for gauges (km/h), ideal for electric scooters / e-motorcycles.
    public var maxScaleKmh: Double

    /// Retained for source compatibility with optional user extensions.
    public var leanAngleDeg: Double
    public var maxLeftLeanDeg: Double
    public var maxRightLeanDeg: Double

    /// Optional live Amap cycling navigation HUD state consumed by navigation themes.
    public var navigation: NavigationHUDState?

    /// Factory Ninebot TPMS (`0x04:0x8A`) front/rear tire pressure & temperature (empty when unsupported).
    public var tirePressure: TirePressureReading

    /// Gen2 original vehicle single-trip distance (`0x01:0xB9`, `0.1 km`) & running time (`0x01:0xBA`, `1 s`).
    public var vehicleTripDistanceKm: Double?
    public var vehicleRunningTimeSec: TimeInterval?

    /// Amap weather + rain alert (empty until an Amap Key and GPS fix are available).
    public var weather: WeatherReading

    /// Global Nitro Boost (`氮气模式`) live state (factory `0x01:0x5E` or cross-power algorithmic boost).
    public var nitro: NitroReading

    public init(
        speedKmh: Double = 0,
        maxSpeedKmh: Double = 0,
        avgSpeedKmh: Double = 0,
        tripDistanceKm: Double = 0,
        tripDurationSec: TimeInterval = 0,
        altitudeMeters: Double = 0,
        headingDegrees: Double = 0,
        gpsAccuracyMeters: Double = -1,
        hasGPSFix: Bool = false,
        leanAngleDeg: Double = 0,
        maxLeftLeanDeg: Double = 0,
        maxRightLeanDeg: Double = 0,
        longitudinalG: Double = 0,
        telemetrySource: TelemetrySource = .gpsIMU,
        vehiclePowerWatts: Double? = nil,
        peakPowerWatts: Double = 0,
        peakRegenWatts: Double = 0,
        vehicleBatteryPercent: Int? = nil,
        vehicleBatteryVoltage: Double? = nil,
        batterySourceKind: BatterySourceKind = .none,
        batteryNominalVoltage: Int? = nil,
        batteryIsEstimated: Bool = false,
        vehicleRangeKm: Double? = nil,
        vehicleMainPowerOn: Bool? = nil,
        bleConnected: Bool = false,
        batteryLevel: Double = -1,
        isCharging: Bool = false,
        speedHistory: [Double] = [],
        timestamp: Date = Date(),
        isSimulated: Bool = false,
        dashboardConnected: Bool = false,
        maxScaleKmh: Double = 80,
        navigation: NavigationHUDState? = nil,
        tirePressure: TirePressureReading = TirePressureReading(),
        vehicleTripDistanceKm: Double? = nil,
        vehicleRunningTimeSec: TimeInterval? = nil,
        weather: WeatherReading = WeatherReading(),
        nitro: NitroReading = NitroReading()
    ) {
        self.speedKmh = speedKmh
        self.maxSpeedKmh = maxSpeedKmh
        self.avgSpeedKmh = avgSpeedKmh
        self.tripDistanceKm = tripDistanceKm
        self.tripDurationSec = tripDurationSec
        self.altitudeMeters = altitudeMeters
        self.headingDegrees = headingDegrees
        self.gpsAccuracyMeters = gpsAccuracyMeters
        self.hasGPSFix = hasGPSFix
        self.leanAngleDeg = leanAngleDeg
        self.maxLeftLeanDeg = maxLeftLeanDeg
        self.maxRightLeanDeg = maxRightLeanDeg
        self.longitudinalG = longitudinalG
        self.telemetrySource = telemetrySource
        self.vehiclePowerWatts = vehiclePowerWatts
        self.peakPowerWatts = peakPowerWatts
        self.peakRegenWatts = peakRegenWatts
        self.vehicleBatteryPercent = vehicleBatteryPercent
        self.vehicleBatteryVoltage = vehicleBatteryVoltage
        self.batterySourceKind = batterySourceKind
        self.batteryNominalVoltage = batteryNominalVoltage
        self.batteryIsEstimated = batteryIsEstimated
        self.vehicleRangeKm = vehicleRangeKm
        self.vehicleMainPowerOn = vehicleMainPowerOn
        self.bleConnected = bleConnected
        self.batteryLevel = batteryLevel
        self.isCharging = isCharging
        self.speedHistory = speedHistory
        self.timestamp = timestamp
        self.isSimulated = isSimulated
        self.dashboardConnected = dashboardConnected
        self.maxScaleKmh = maxScaleKmh
        self.navigation = navigation
        self.tirePressure = tirePressure
        self.vehicleTripDistanceKm = vehicleTripDistanceKm
        self.vehicleRunningTimeSec = vehicleRunningTimeSec
        self.weather = weather
        self.nitro = nitro
    }

    /// Prefers Gen2 original vehicle trip distance (`0x01:0xB9`) when live & non-simulated, falling back to App stats.
    public var displayedTripDistanceKm: Double {
        if !isSimulated, let vDist = vehicleTripDistanceKm {
            return max(0.0, vDist)
        }
        return max(0.0, tripDistanceKm)
    }

    public var usesVehicleTripDistance: Bool {
        !isSimulated && vehicleTripDistanceKm != nil
    }

    /// Prefers Gen2 original vehicle running time (`0x01:0xBA`) when live & non-simulated, falling back to App stats.
    public var displayedTripDurationSec: TimeInterval {
        if !isSimulated, let vDur = vehicleRunningTimeSec {
            return max(0.0, vDur)
        }
        return max(0.0, tripDurationSec)
    }

    public var usesVehicleRunningTime: Bool {
        !isSimulated && vehicleRunningTimeSec != nil
    }

    public var rideDurationLabel: String {
        usesVehicleRunningTime ? "运行时长" : "骑行时长"
    }

    public var compassLabel: String {
        let normalized = ((headingDegrees.truncatingRemainder(dividingBy: 360)) + 360)
            .truncatingRemainder(dividingBy: 360)
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let idx = Int((normalized + 22.5) / 45.0) % 8
        return dirs[idx]
    }

    public var formattedDuration: String {
        let total = max(0, Int(displayedTripDurationSec))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public static func formatPower(_ watts: Double?, compact: Bool = false) -> String {
        guard let watts else { return compact ? "--" : "-- W" }
        let rounded = Int(watts.rounded())
        if abs(rounded) >= 1000 {
            let kw = Double(rounded) / 1000.0
            return compact ? String(format: "%.1fkW", kw) : String(format: "%.1f kW", kw)
        }
        return compact ? "\(rounded)W" : "\(rounded) W"
    }
}

/// Deterministic, smooth ride telemetry simulator for desk debugging & previewing.
public final class DemoRideSimulator {
    private var elapsed: TimeInterval = 0
    private var distanceKm: Double = 4.28
    private var maxSpeed: Double = 58.6
    private var peakPower: Double = 2860
    private var peakRegen: Double = -580
    private var lastSpeed: Double = 36.0
    private var history: [Double] = []
    private var lastHistoryTick: TimeInterval = -1

    public init() {
        for i in 0..<60 {
            let t = -Double(59 - i) * 0.35
            history.append(Self.speedAt(t))
        }
        lastSpeed = history.last ?? 36.0
    }

    private static func speedAt(_ t: TimeInterval) -> Double {
        let wave1 = sin(t * 0.22 + 0.5)
        let wave2 = sin(t * 0.57 + 1.2)
        let wave3 = cos(t * 0.13)
        let raw = 38.0 + 21.0 * wave1 + 9.5 * wave2 + 6.0 * wave3
        return min(max(raw, 0), 76.0)
    }

    public func reset() {
        elapsed = 0
        distanceKm = 0
        maxSpeed = 0
        peakPower = 0
        peakRegen = 0
        lastSpeed = 0
        history.removeAll()
        lastHistoryTick = -1
    }

    public func advance(
        dt: TimeInterval,
        dashboardConnected: Bool,
        batteryLevel: Double = 0.84,
        navSimpleMode: Bool = false,
        includeNavigation: Bool = true,
        includeTirePressure: Bool = true
    ) -> TelemetrySnapshot {
        let step = min(max(dt, 0.001), 0.25)
        elapsed += step

        let speed = Self.speedAt(elapsed)
        let accelMps2 = ((speed - lastSpeed) / 3.6) / step
        let gForce = min(max(accelMps2 / 9.81 * 2.2, -1.0), 1.0)
        lastSpeed = speed

        // Realistic electric two-wheeler power profile: cruise drag + strong acceleration draw / regen braking
        let cruiseWatts = speed > 1.0 ? (140.0 + speed * 14.5 + speed * speed * 0.14) : 0.0
        let rawWatts: Double
        if accelMps2 < -0.25 && speed > 4.0 {
            rawWatts = max(-1100.0, accelMps2 * 460.0)
        } else {
            rawWatts = min(3600.0, max(0.0, cruiseWatts + accelMps2 * 920.0))
        }
        if rawWatts > peakPower { peakPower = rawWatts }
        if rawWatts < peakRegen { peakRegen = rawWatts }

        distanceKm += (speed / 3600.0) * step
        maxSpeed = max(maxSpeed, speed)

        let heading = (42.0 + elapsed * 4.5 + 35.0 * sin(elapsed * 0.18))
            .truncatingRemainder(dividingBy: 360)
        let altitude = 38.0 + 14.0 * sin(elapsed * 0.07)

        if elapsed - lastHistoryTick >= 0.35 || history.isEmpty {
            lastHistoryTick = elapsed
            history.append(speed)
            if history.count > 60 {
                history.removeFirst(history.count - 60)
            }
        }

        let avg = elapsed > 1 ? min(maxSpeed, max(28.4, (distanceKm / ((elapsed + 510) / 3600.0)))) : speed

        return TelemetrySnapshot(
            speedKmh: speed,
            maxSpeedKmh: maxSpeed,
            avgSpeedKmh: avg,
            tripDistanceKm: distanceKm,
            tripDurationSec: elapsed + 510,
            altitudeMeters: altitude,
            headingDegrees: heading < 0 ? heading + 360 : heading,
            gpsAccuracyMeters: 3.8,
            hasGPSFix: true,
            longitudinalG: gForce,
            telemetrySource: .demo,
            vehiclePowerWatts: rawWatts,
            peakPowerWatts: peakPower,
            peakRegenWatts: peakRegen,
            vehicleBatteryPercent: 86,
            vehicleBatteryVoltage: 79.4,
            batterySourceKind: .demo,
            batteryNominalVoltage: 72,
            batteryIsEstimated: false,
            vehicleRangeKm: max(12.0, 58.5 - distanceKm * 0.8),
            vehicleMainPowerOn: true,
            bleConnected: false,
            batteryLevel: batteryLevel,
            isCharging: false,
            speedHistory: history,
            timestamp: Date(),
            isSimulated: true,
            dashboardConnected: dashboardConnected,
            maxScaleKmh: 80,
            navigation: includeNavigation
                ? CyclingNavigationEngine.makeDemoHUDState(
                    elapsedSec: elapsed,
                    speedKmh: speed,
                    headingDegrees: heading < 0 ? heading + 360 : heading,
                    simpleMode: navSimpleMode
                )
                : nil,
            tirePressure: includeTirePressure
                ? TirePressureReading(
                    frontPressureBar: 2.4,
                    frontTemperatureC: 25.0 + min(4.0, elapsed * 0.02),
                    rearPressureBar: 2.6,
                    rearTemperatureC: 30.0 + min(5.0, elapsed * 0.025),
                    isSamplePreview: true
                )
                : TirePressureReading()
        )
    }
}
