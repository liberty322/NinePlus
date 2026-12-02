// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// User-supplied Ninebot BLE V2 credentials persisted securely in Keychain (never hardcoded).
public struct NinebotBLECredentials: Codable, Sendable, Equatable {
    public var sn: String
    public var bleKeyHex: String
    public var protocolKind: NinebotBLEProtocolKind
    public var preferredPeripheralID: String?
    public var preferredDeviceName: String?

    public init(
        sn: String,
        bleKeyHex: String,
        protocolKind: NinebotBLEProtocolKind = .v2Auth,
        preferredPeripheralID: String? = nil,
        preferredDeviceName: String? = nil
    ) {
        self.sn = sn.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.bleKeyHex = bleKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.protocolKind = protocolKind
        self.preferredPeripheralID = preferredPeripheralID
        let trimmedName = preferredDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferredDeviceName = (trimmedName?.isEmpty == false) ? trimmedName : nil
    }

    /// Exact BLE broadcast name used for `0x5B PRE_COMM` key derivation (falls back to `sn`).
    public var effectiveBLEName: String {
        if let preferredDeviceName, !preferredDeviceName.isEmpty {
            return preferredDeviceName
        }
        return sn
    }

    public var snData: Data? {
        guard !sn.isEmpty else { return nil }
        return sn.data(using: .ascii)
    }

    public var bleKeyData: Data? {
        Data(ninebotHexString: bleKeyHex)
    }

    public var isConfigured: Bool {
        let keyLen = bleKeyData?.count ?? 0
        return sn.count >= 4 && (keyLen == 16 || keyLen == 32)
    }

    /// Safe masked representation for internal diagnostics (`0011****eeff`); never logs full key.
    public var maskedBLEKey: String {
        guard bleKeyHex.count >= 8 else { return "****" }
        return "\(bleKeyHex.prefix(4))****\(bleKeyHex.suffix(4))"
    }

    /// User-facing status summary that avoids exposing any underlying key material or internal attribute names.
    public func authorizationStatusSummary() -> String {
        isConfigured ? "已配置" : "未配置"
    }
}

public struct ParsedBLEKeyPayload: Sendable, Equatable {
    public let bleKeyHex: String

    public init(bleKeyHex: String) {
        self.bleKeyHex = bleKeyHex
    }
}

public enum NinebotBLEConfigError: LocalizedError, Equatable, Sendable {
    case emptyInput
    case invalidHexKey
    case invalidSN

    public var errorDescription: String? {
        switch self {
        case .emptyInput: return "请输入 32 位或 64 位十六进制离线凭证"
        case .invalidHexKey: return "离线凭证必须是 32 位或 64 位十六进制字符"
        case .invalidSN: return "车辆 SN 格式无效，请输入车辆编号或蓝牙名"
        }
    }
}

/// Parses and validates a bare 32-char (16B) or 64-char (32B) HEX offline credential and vehicle SN / BLE name.
public enum NinebotBLECredentialParser {
    public static func validateSN(_ raw: String) throws -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard cleaned.count >= 4, cleaned.count <= 32,
              cleaned.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            throw NinebotBLEConfigError.invalidSN
        }
        return cleaned
    }

    public static func parseKeyInput(_ raw: String) throws -> ParsedBLEKeyPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw NinebotBLEConfigError.emptyInput }
        let hex = try normalizeHexKey(trimmed)
        return ParsedBLEKeyPayload(bleKeyHex: hex)
    }

    public static func normalizeHexKey(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("0x") {
            s = String(s.dropFirst(2))
        }
        let cleaned = s.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard (cleaned.count == 32 || cleaned.count == 64),
              let decoded = Data(ninebotHexString: cleaned),
              (decoded.count == 16 || decoded.count == 32) else {
            throw NinebotBLEConfigError.invalidHexKey
        }
        return cleaned
    }
}

/// Abstract credential & profile persistence store (implemented by Security Keychain on iOS and in-memory in tests).
public protocol NinebotCredentialStoreProtocol: AnyObject {
    func loadCredentials() throws -> NinebotBLECredentials?
    func saveCredentials(_ credentials: NinebotBLECredentials) throws
    func deleteCredentials() throws

    func loadProfile() throws -> NinebotVehicleProfile?
    func saveProfile(_ profile: NinebotVehicleProfile) throws
}

/// Thread-safe in-memory credential store for headless tests and macOS CLI preview.
public final class InMemoryNinebotCredentialStore: NinebotCredentialStoreProtocol {
    private let lock = NSLock()
    private var credentials: NinebotBLECredentials?
    private var profile: NinebotVehicleProfile?

    public init(credentials: NinebotBLECredentials? = nil, profile: NinebotVehicleProfile? = nil) {
        self.credentials = credentials
        self.profile = profile
    }

    public func loadCredentials() throws -> NinebotBLECredentials? {
        lock.withLock { credentials }
    }

    public func saveCredentials(_ credentials: NinebotBLECredentials) throws {
        lock.withLock { self.credentials = credentials }
    }

    public func deleteCredentials() throws {
        lock.withLock { self.credentials = nil }
    }

    public func loadProfile() throws -> NinebotVehicleProfile? {
        lock.withLock { profile }
    }

    public func saveProfile(_ profile: NinebotVehicleProfile) throws {
        lock.withLock { self.profile = profile }
    }
}

// MARK: - Hex Data Helpers

public extension Data {
    init?(ninebotHexString hex: String) {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = hexNibble(chars[i]), let lo = hexNibble(chars[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        self = out
    }

    var ninebotHexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

private func hexNibble(_ c: Character) -> UInt8? {
    switch c {
    case "0"..."9": return UInt8(c.asciiValue! - Character("0").asciiValue!)
    case "a"..."f": return UInt8(c.asciiValue! - Character("a").asciiValue! + 10)
    case "A"..."F": return UInt8(c.asciiValue! - Character("A").asciiValue! + 10)
    default: return nil
    }
}
