// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Cycling route preference matching Amap v5 `electrobike` vs `bicycling` endpoints.
public enum NavigationTravelMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case electrobike = "electrobike"
    case bicycling = "bicycling"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .electrobike: return "电动车骑行"
        case .bicycling: return "自行车骑行"
        }
    }

    public var shortLabel: String {
        switch self {
        case .electrobike: return "电动车"
        case .bicycling: return "自行车"
        }
    }
}

/// High-level navigation session state consumed by both App UI and DashCanvas themes.
public enum NavigationStatus: String, Codable, Sendable {
    case idle = "idle"
    case planning = "planning"
    case navigating = "navigating"
    case rerouting = "rerouting"
    case arrived = "arrived"
    case error = "error"
}

/// Turn-by-turn maneuver classification rendered as crisp high-contrast vector arrows.
public enum NavigationManeuver: String, Codable, Sendable {
    case straight = "straight"
    case left = "left"
    case right = "right"
    case slightLeft = "slight_left"
    case slightRight = "slight_right"
    case sharpLeft = "sharp_left"
    case sharpRight = "sharp_right"
    case uTurn = "u_turn"
    case roundabout = "roundabout"
    case arrive = "arrive"
    case unknown = "unknown"

    public var shortChineseAction: String {
        switch self {
        case .straight: return "直行"
        case .left: return "左转"
        case .right: return "右转"
        case .slightLeft: return "左前方"
        case .slightRight: return "右前方"
        case .sharpLeft: return "向左后转"
        case .sharpRight: return "向右后转"
        case .uTurn: return "掉头"
        case .roundabout: return "环岛"
        case .arrive: return "到达"
        case .unknown: return "沿路骑行"
        }
    }

    /// Parses Amap `navi.action` / `assistant_action` / `instruction` text into a canonical maneuver icon.
    public static func fromAmapAction(_ action: String, assistantAction: String = "", instruction: String = "") -> NavigationManeuver {
        let combined = "\(action) \(assistantAction)".trimmingCharacters(in: .whitespacesAndNewlines)
        let source = combined.isEmpty ? instruction : combined
        if source.contains("到达") || source.contains("目的地") { return .arrive }
        if source.contains("掉头") || source.contains("调头") { return .uTurn }
        if source.contains("环岛") { return .roundabout }
        if source.contains("左后") { return .sharpLeft }
        if source.contains("右后") { return .sharpRight }
        if source.contains("向左前方") || source.contains("左前方") || source.contains("靠左") || source.contains("微左") {
            return .slightLeft
        }
        if source.contains("向右前方") || source.contains("右前方") || source.contains("靠右") || source.contains("微右") {
            return .slightRight
        }
        if source.contains("左转") { return .left }
        if source.contains("右转") { return .right }
        if source.contains("直行") || source.contains("骑行") { return .straight }
        return .straight
    }
}

/// Geographic coordinate pair (GCJ-02 inside Amap routes & POIs; raw GPS is tagged WGS-84 before conversion).
public struct NavigationGeoPoint: Equatable, Hashable, Codable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Formats as Amap `lng,lat` query parameter with 6 decimal places (~0.1 m precision).
    public var amapLngLatString: String {
        String(format: "%.6f,%.6f", longitude, latitude)
    }

    public static func parseAmapLngLat(_ raw: String) -> NavigationGeoPoint? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        guard parts.count == 2,
              let lng = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let lat = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              lat.isFinite, lng.isFinite,
              abs(lat) <= 90.0, abs(lng) <= 180.0 else {
            return nil
        }
        return NavigationGeoPoint(latitude: lat, longitude: lng)
    }
}

/// Searchable destination candidate returned by Amap `inputtips` or `place/text`.
public struct NavigationPOI: Equatable, Codable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let address: String
    public let district: String
    public let coordinate: NavigationGeoPoint
    public let distanceMeters: Double?

    public init(
        id: String,
        name: String,
        address: String,
        district: String,
        coordinate: NavigationGeoPoint,
        distanceMeters: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.district = district
        self.coordinate = coordinate
        self.distanceMeters = distanceMeters
    }

    public var subtitle: String {
        let parts = [district, address].filter { !$0.isEmpty }
        if parts.isEmpty { return "目的地" }
        return parts.joined(separator: " · ")
    }
}

/// Single step in a planned Amap cycling/e-bike route.
public struct NavigationRouteStep: Equatable, Codable, Sendable {
    public let instruction: String
    public let roadName: String
    public let orientation: String
    public let distanceMeters: Double
    public let durationSeconds: Double
    public let maneuver: NavigationManeuver
    public let rawAction: String
    public let polyline: [NavigationGeoPoint]

    public init(
        instruction: String,
        roadName: String,
        orientation: String,
        distanceMeters: Double,
        durationSeconds: Double,
        maneuver: NavigationManeuver,
        rawAction: String,
        polyline: [NavigationGeoPoint]
    ) {
        self.instruction = instruction
        self.roadName = roadName
        self.orientation = orientation
        self.distanceMeters = distanceMeters
        self.durationSeconds = durationSeconds
        self.maneuver = maneuver
        self.rawAction = rawAction
        self.polyline = polyline
    }
}

/// Complete planned cycling route returned by Amap Web Service v5.
public struct NavigationRoute: Equatable, Codable, Sendable {
    public let travelMode: NavigationTravelMode
    public let origin: NavigationGeoPoint
    public let destination: NavigationGeoPoint
    public let destinationName: String
    public let totalDistanceMeters: Double
    public let totalDurationSeconds: Double
    public let steps: [NavigationRouteStep]

    public init(
        travelMode: NavigationTravelMode,
        origin: NavigationGeoPoint,
        destination: NavigationGeoPoint,
        destinationName: String,
        totalDistanceMeters: Double,
        totalDurationSeconds: Double,
        steps: [NavigationRouteStep]
    ) {
        self.travelMode = travelMode
        self.origin = origin
        self.destination = destination
        self.destinationName = destinationName
        self.totalDistanceMeters = totalDistanceMeters
        self.totalDurationSeconds = totalDurationSeconds
        self.steps = steps
    }
}

/// Screen-space point relative to the rider marker anchor inside the left symmetric map viewport (in pixels).
public struct NavigationMapPoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Render-ready immutable navigation HUD state carried inside `TelemetrySnapshot`.
/// Consumed directly by cross-platform `NavHudTheme.swift` (and its transpiled Kotlin twin).
public struct NavigationHUDState: Equatable, Sendable {
    public let status: NavigationStatus
    public let travelMode: NavigationTravelMode
    public let destinationName: String
    public let maneuver: NavigationManeuver
    public let nextTurnDistanceMeters: Double
    public let nextRoadName: String
    public let instructionText: String
    public let remainingDistanceMeters: Double
    public let remainingDurationSeconds: Double
    public let routeProgress: Double
    public let offRouteMeters: Double
    public let hasMapBackdrop: Bool
    public let mapBackdropOffsetX: Double
    public let mapBackdropOffsetY: Double
    public let mapBackdropScale: Double
    public let mapBackdropToken: Int
    public let mapHeadingDeg: Double
    public let mapScaleMetersPerPx: Double
    public let upcomingPoints: [NavigationMapPoint]
    public let passedPoints: [NavigationMapPoint]
    public let hasNextTurnPoint: Bool
    public let nextTurnX: Double
    public let nextTurnY: Double
    public let hasDestPoint: Bool
    public let destX: Double
    public let destY: Double
    public let isDemoRoute: Bool
    public let simpleMode: Bool

    public init(
        status: NavigationStatus = .idle,
        travelMode: NavigationTravelMode = .electrobike,
        destinationName: String = "",
        maneuver: NavigationManeuver = .straight,
        nextTurnDistanceMeters: Double = 0,
        nextRoadName: String = "",
        instructionText: String = "",
        remainingDistanceMeters: Double = 0,
        remainingDurationSeconds: Double = 0,
        routeProgress: Double = 0,
        offRouteMeters: Double = 0,
        hasMapBackdrop: Bool = false,
        mapBackdropOffsetX: Double = 0,
        mapBackdropOffsetY: Double = 0,
        mapBackdropScale: Double = 1.0,
        mapBackdropToken: Int = 0,
        mapHeadingDeg: Double = 0,
        mapScaleMetersPerPx: Double = 1.8,
        upcomingPoints: [NavigationMapPoint] = [],
        passedPoints: [NavigationMapPoint] = [],
        hasNextTurnPoint: Bool = false,
        nextTurnX: Double = 0,
        nextTurnY: Double = 0,
        hasDestPoint: Bool = false,
        destX: Double = 0,
        destY: Double = 0,
        isDemoRoute: Bool = false,
        simpleMode: Bool = false
    ) {
        self.status = status
        self.travelMode = travelMode
        self.destinationName = destinationName
        self.maneuver = maneuver
        self.nextTurnDistanceMeters = nextTurnDistanceMeters
        self.nextRoadName = nextRoadName
        self.instructionText = instructionText
        self.remainingDistanceMeters = remainingDistanceMeters
        self.remainingDurationSeconds = remainingDurationSeconds
        self.routeProgress = routeProgress
        self.offRouteMeters = offRouteMeters
        self.hasMapBackdrop = hasMapBackdrop
        self.mapBackdropOffsetX = mapBackdropOffsetX
        self.mapBackdropOffsetY = mapBackdropOffsetY
        self.mapBackdropScale = mapBackdropScale
        self.mapBackdropToken = mapBackdropToken
        self.mapHeadingDeg = mapHeadingDeg
        self.mapScaleMetersPerPx = mapScaleMetersPerPx
        self.upcomingPoints = upcomingPoints
        self.passedPoints = passedPoints
        self.hasNextTurnPoint = hasNextTurnPoint
        self.nextTurnX = nextTurnX
        self.nextTurnY = nextTurnY
        self.hasDestPoint = hasDestPoint
        self.destX = destX
        self.destY = destY
        self.isDemoRoute = isDemoRoute
        self.simpleMode = simpleMode
    }
}

/// Masking helper so user Amap keys are never printed verbatim to logs.
public enum AmapKeyRedactor {
    public static func mask(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "(未配置)" }
        if trimmed.count <= 8 { return "****" }
        let prefix = trimmed.prefix(4)
        let suffix = trimmed.suffix(4)
        return "\(prefix)****\(suffix)"
    }
}
