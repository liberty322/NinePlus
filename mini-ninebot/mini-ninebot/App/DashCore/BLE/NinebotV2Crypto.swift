// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import CommonCrypto
import CryptoKit
import Foundation

// MARK: - Errors

public enum NinebotV2CryptoError: LocalizedError, Equatable, Sendable {
    case invalidKeyLength(Int)
    case invalidAuthParamLength(Int)
    case invalidBlockLength(Int)
    case cryptoOperationFailed(Int32)
    case invalidFrameHeader
    case checksumMismatch
    case invalidPreCommPayload(Int)
    case vehicleNotPaired
    case authRejected(index: UInt8)
    case invalidSNLength(Int)
    case counterZeroDowngrade
    case staleSerial
    case serialExhausted
    case macVerificationFailed
    case frameTooShort(Int)
    case payloadTooLarge(Int)
    case forbiddenTargetBoard(UInt8)
    case forbiddenPairingBoard(UInt8)
    case invalidPairingState
    case notAuthenticated

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength(let n): return "蓝牙密钥长度无效（实际 \(n) 字节）"
        case .invalidAuthParamLength(let n): return "车辆认证随机数长度无效（实际 \(n) 字节）"
        case .invalidBlockLength(let n): return "AES 块长度无效（实际 \(n) 字节）"
        case .cryptoOperationFailed(let code): return "AES-ECB 执行失败 (\(code))"
        case .invalidFrameHeader: return "无效的九号 V2 帧头或指令码"
        case .checksumMismatch: return "0x5B 预通信校验和不匹配"
        case .invalidPreCommPayload(let n): return "0x5B 预通信负载长度无效（实际 \(n) 字节）"
        case .vehicleNotPaired: return "车辆尚未完成蓝牙配对（0x5B index=0）"
        case .authRejected(let idx): return "车辆拒绝了 0x5D 认证（index=\(idx)）"
        case .invalidSNLength(let n): return "车辆 SN 长度无效（实际 \(n) 字节）"
        case .counterZeroDowngrade: return "检测到 serial=0 降级异常帧，已拒绝"
        case .staleSerial: return "检测到过期或重放会话序号，已拒绝"
        case .serialExhausted: return "会话序号已达上限，需重新连接"
        case .macVerificationFailed: return "密文会话帧 MAC 校验失败"
        case .frameTooShort(let n): return "帧长度过短（\(n) 字节）"
        case .payloadTooLarge(let n): return "帧负载超长（\(n) 字节）"
        case .forbiddenTargetBoard(let board):
            return String(format: "安全拦截：禁止向非 TFT 板地址 0x%02X 发送投屏指令（仅允许 TFT 屏幕板）", board)
        case .forbiddenPairingBoard(let board):
            return String(format: "安全拦截：禁止向非蓝牙板地址 0x%02X 发送配对指令", board)
        case .invalidPairingState: return "当前蓝牙会话未处于配对阶段，禁止发送配对写密帧"
        case .notAuthenticated: return "蓝牙会话尚未通过认证"
        }
    }
}

// MARK: - Native CommonCrypto AES-128-ECB Primitive

enum NinebotAES128ECB {
    static func encryptBlock(_ block: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard key.count == kCCKeySizeAES128 else {
            throw NinebotV2CryptoError.invalidKeyLength(key.count)
        }
        guard block.count == kCCBlockSizeAES128 else {
            throw NinebotV2CryptoError.invalidBlockLength(block.count)
        }
        var out = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLen = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode),
            key,
            kCCKeySizeAES128,
            nil,
            block,
            kCCBlockSizeAES128,
            &out,
            kCCBlockSizeAES128,
            &outLen
        )
        guard status == kCCSuccess, outLen == kCCBlockSizeAES128 else {
            throw NinebotV2CryptoError.cryptoOperationFailed(status)
        }
        return out
    }
}

private func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<a.count {
        diff |= a[i] ^ b[i]
    }
    return diff == 0
}

// MARK: - V2 Handshake Info

public struct NinebotV2HandshakeInfo: Sendable, Equatable {
    public let sn: String
    public let preCommIndex: UInt8
    public let authIndex: UInt8
    public let diagnosticSummary: String

    public init(
        sn: String,
        preCommIndex: UInt8,
        authIndex: UInt8,
        diagnosticSummary: String = ""
    ) {
        self.sn = sn
        self.preCommIndex = preCommIndex
        self.authIndex = authIndex
        self.diagnosticSummary = diagnosticSummary
    }
}

// MARK: - V2 Session Cipher (0x5B PRE_COMM -> 0x5D AUTH -> 5A A5 Encrypted Read-Only Session)

/// Strictly read-only Ninebot V2 BLE encryption primitive & frame builder.
/// - Implements the standard Ninebot V2 framing (`5A A5 LEN`, 13-byte overhead, `LEN <= 242`):
///   - `serial == 0` (`0x5B PRE_COMM` only): seed-masked XOR + 16-bit inverted sum checksum over body.
///   - `serial > 0` (`0x5D AUTH` and session reads): AES-128-CTR body + 4-byte CBC-MAC + 16-bit rolling serial.
/// - Deliberately omits `SET_PWD (0x5C)` and all vehicle-control/parameter-write commands by design.
public final class NinebotV2SessionCipher {
    public static let maxPayloadLength = 242

    static let seedConstant: [UInt8] = [
        0x97, 0xCF, 0xB8, 0x02, 0x84, 0x41, 0x43, 0xDE,
        0x56, 0x00, 0x2B, 0x3B, 0x34, 0x78, 0x0A, 0x5D
    ]

    public private(set) var aesKey: Data
    private var aesKeyBytes: [UInt8]
    private var authPrefix8: [UInt8] = [UInt8](repeating: 0, count: 8)
    private var isAuthSessionActive: Bool = false
    private var isPairingSessionActive: Bool = false
    public private(set) var txCounter: UInt32 = 0
    public private(set) var rxCounter: UInt32 = 0

    public init() {
        let initial = Self.deriveKey(first: nil, second: nil)
        self.aesKeyBytes = initial
        self.aesKey = Data(initial)
    }

    /// Internal initializer for deterministic serial-rollover unit tests.
    init(txCounter: UInt32, rxCounter: UInt32) {
        let initial = Self.deriveKey(first: nil, second: nil)
        self.aesKeyBytes = initial
        self.aesKey = Data(initial)
        self.txCounter = txCounter
        self.rxCounter = rxCounter
    }

    /// Extracts the last 16 UTF-8 bytes of a vehicle's BLE broadcast name for `0x5B PRE_COMM` key derivation.
    public static func bleNameKeyMaterial(_ bleName: String) -> Data {
        Data(bleName.utf8.suffix(16))
    }

    /// Derives the 16-byte V2 AES key: `SHA1(pad16(first) || pad16(second))[0..<16]`.
    /// A `nil` operand substitutes the fixed 16-byte V2 seed constant.
    public static func deriveKey(first: Data?, second: Data?) -> [UInt8] {
        func pad16(_ value: Data?) -> [UInt8] {
            guard let value else { return seedConstant }
            var out = Array(value.prefix(16))
            if out.count < 16 {
                out.append(contentsOf: repeatElement(0, count: 16 - out.count))
            }
            return out
        }
        var material = [UInt8]()
        material.reserveCapacity(32)
        material.append(contentsOf: pad16(first))
        material.append(contentsOf: pad16(second))
        let digest = Insecure.SHA1.hash(data: material)
        return Array(digest.prefix(16))
    }

    /// 16-bit bitwise-inverted byte sum over encrypted-frame plaintext body (`SRC .. end`), little-endian on wire.
    static func preCommChecksum(_ body: [UInt8]) -> UInt16 {
        var total: UInt16 = 0
        for b in body {
            total &+= UInt16(b)
        }
        return ~total
    }

    public func reset() {
        txCounter = 0
        rxCounter = 0
        isAuthSessionActive = false
        isPairingSessionActive = false
        authPrefix8 = [UInt8](repeating: 0, count: 8)
        setDerivedKey(first: nil, second: nil)
    }

    /// Configures `serial == 0` key state for `0x5B PRE_COMM` using the vehicle's BLE name (last 16 UTF-8 bytes).
    public func configurePreComm(bleName: String) {
        reset()
        setDerivedKey(first: Self.bleNameKeyMaterial(bleName), second: nil)
    }

    /// Transitions from `0x5B PRE_COMM` into explicit owner-confirmed pairing mode (`0x5C SET_PWD`),
    /// deriving the session key from `(bleNameSuffix16, authParam)` with rolling serials starting at `2`.
    /// Read-only sessions (`NinebotV2ReadOnlySession`) never call this method.
    public func activatePairingSession(bleName: String, authParam: Data) throws {
        guard authParam.count == 16 else {
            throw NinebotV2CryptoError.invalidAuthParamLength(authParam.count)
        }
        authPrefix8 = Array(authParam.prefix(8))
        txCounter = 1
        rxCounter = 1
        isAuthSessionActive = false
        isPairingSessionActive = true
        setDerivedKey(first: Self.bleNameKeyMaterial(bleName), second: authParam)
    }

    /// Transitions an active pairing session directly into `0x5D AUTH` after receiving vehicle confirmation
    /// (`0x5C index == 1`), switching the AES key to `deriveKey(newKey, authParam)` while preserving the
    /// active rolling `txCounter`/`rxCounter` sequence.
    public func transitionPairingToAuthSession(bleKey: Data, authParam: Data) throws {
        guard isPairingSessionActive else {
            throw NinebotV2CryptoError.invalidPairingState
        }
        guard bleKey.count == 32 else {
            throw NinebotV2CryptoError.invalidKeyLength(bleKey.count)
        }
        guard authParam.count == 16 else {
            throw NinebotV2CryptoError.invalidAuthParamLength(authParam.count)
        }
        authPrefix8 = Array(authParam.prefix(8))
        isPairingSessionActive = false
        isAuthSessionActive = true
        setDerivedKey(first: bleKey, second: authParam)
    }

    /// Transitions from `0x5B PRE_COMM` into `serial >= 2` authenticated V2 session mode (`0x5D AUTH` and reads).
    /// Accepts 16-byte or 32-byte user-supplied V2 key material (first 16 bytes participate in SHA-1 derivation).
    public func activateAuthSession(bleKey: Data, authParam: Data) throws {
        guard bleKey.count == 16 || bleKey.count == 32 else {
            throw NinebotV2CryptoError.invalidKeyLength(bleKey.count)
        }
        guard authParam.count == 16 else {
            throw NinebotV2CryptoError.invalidAuthParamLength(authParam.count)
        }
        authPrefix8 = Array(authParam.prefix(8))
        txCounter = 1
        rxCounter = 1
        isPairingSessionActive = false
        isAuthSessionActive = true
        setDerivedKey(first: bleKey, second: authParam)
    }

    /// Internal setter used by unit tests (e.g., rollover vectors) to configure key & nonce without resetting counters.
    func setKeyAndAuthParamForTesting(first: Data?, second: Data?, authParam: Data) throws {
        guard authParam.count == 16 else {
            throw NinebotV2CryptoError.invalidAuthParamLength(authParam.count)
        }
        authPrefix8 = Array(authParam.prefix(8))
        setDerivedKey(first: first, second: second)
    }

    private func setDerivedKey(first: Data?, second: Data?) {
        let derived = Self.deriveKey(first: first, second: second)
        aesKeyBytes = derived
        aesKey = Data(derived)
    }

    // MARK: - Strictly Read-Only & Whitelisted Outbound Frame Builders (NO 0x5C SET_PWD)

    /// Builds a `serial == 0` `0x5B PRE_COMM` challenge frame (`3E -> bleBoard, cmd=0x5B, idx=0x00, len=0`).
    public func encryptPreComm(bleBoard: UInt8 = 0x04) throws -> (wire: Data, counter: UInt32) {
        let plain = Data([0x5A, 0xA5, 0x00, 0x3E, bleBoard, 0x5B, 0x00])
        return try encryptFrameInternal(plain)
    }

    /// Builds an encrypted `0x5C SET_PWD` frame (`3E -> bleBoard, cmd=0x5C, idx=0x00, payload=32B random key`).
    /// Strictly gated to explicit owner-confirmed pairing sessions (`isPairingSessionActive && !isAuthSessionActive`)
    /// targeting only a BLE board (never DIS/VCU/TFT/App boards).
    public func encryptSetPassword(bleBoard: UInt8 = 0x04, newKey: Data) throws -> (wire: Data, counter: UInt32) {
        guard isPairingSessionActive && !isAuthSessionActive else {
            throw NinebotV2CryptoError.invalidPairingState
        }
        guard bleBoard != 0x01,
              bleBoard != 0x09,
              bleBoard != 0x16,
              bleBoard != 0x23,
              bleBoard != 0x3E else {
            throw NinebotV2CryptoError.forbiddenPairingBoard(bleBoard)
        }
        guard newKey.count == 32 else {
            throw NinebotV2CryptoError.invalidKeyLength(newKey.count)
        }
        var plain = Data(capacity: 7 + newKey.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(newKey.count), 0x3E, bleBoard, 0x5C, 0x00])
        plain.append(newKey)
        return try encryptFrameInternal(plain)
    }

    /// Builds an encrypted `0x5D AUTH` frame (`3E -> bleBoard, cmd=0x5D, idx=0x00, payload=vehicleSN`).
    public func encryptAuth(bleBoard: UInt8 = 0x04, vehicleSN: Data) throws -> (wire: Data, counter: UInt32) {
        guard !vehicleSN.isEmpty, vehicleSN.count <= 64 else {
            throw NinebotV2CryptoError.invalidSNLength(vehicleSN.count)
        }
        var plain = Data(capacity: 7 + vehicleSN.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(vehicleSN.count), 0x3E, bleBoard, 0x5D, 0x00])
        plain.append(vehicleSN)
        return try encryptFrameInternal(plain)
    }

    /// Strictly read-only register query (`cmd = 0x01` hardcoded; write/control commands are prohibited by design).
    public func encryptRead(board: UInt8, register: UInt8, readLength: UInt8) throws -> (wire: Data, counter: UInt32) {
        let plain = Data([0x5A, 0xA5, 0x01, 0x3E, board, 0x01, register, readLength])
        return try encryptFrameInternal(plain)
    }

    /// Strictly whitelisted TFT projection command (`cmd = 0x71`, closed enum `NinebotTFTProjectionCommand` only).
    /// Explicitly rejects vehicle control / telemetry boards (`0x01` DIS, `0x04` BLE, `0x09` VCU, `0x16` Scooter VCU, `0x3E` App).
    public func encryptTFTProjectionCommand(
        tftBoard: UInt8 = 0x23,
        command: NinebotTFTProjectionCommand
    ) throws -> (wire: Data, counter: UInt32) {
        guard tftBoard != 0x01,
              tftBoard != 0x04,
              tftBoard != 0x09,
              tftBoard != 0x16,
              tftBoard != 0x3E else {
            throw NinebotV2CryptoError.forbiddenTargetBoard(tftBoard)
        }
        let payload = command.payloadBytes
        var plain = Data(capacity: 7 + payload.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(payload.count), 0x3E, tftBoard, 0x71, command.indexByte])
        plain.append(contentsOf: payload)
        return try encryptFrameInternal(plain)
    }

    /// Strictly whitelisted 5-inch TFT projection overlay font appearance command (`cmd = 0x06 writeNR, idx = 0xF7`).
    /// Closed enum `NinebotTFTNaviThemeAppearance` restricts payload to `[01 00 01 00]` (night/white) or `[01 00 00 00]` (day/black).
    /// Enforces a strict single-board whitelist (`tftBoard == 0x23` ONLY) and requires an active encrypted session (`serial >= 2`)
    /// before consuming a rolling counter or constructing any ciphertext.
    public func encryptTFTNaviThemeCommand(
        tftBoard: UInt8 = 0x23,
        appearance: NinebotTFTNaviThemeAppearance
    ) throws -> (wire: Data, counter: UInt32) {
        guard tftBoard == 0x23 else {
            throw NinebotV2CryptoError.forbiddenTargetBoard(tftBoard)
        }
        guard isAuthSessionActive && txCounter >= 1 else {
            throw NinebotV2CryptoError.notAuthenticated
        }
        let payload = appearance.payloadBytes
        var plain = Data(capacity: 7 + payload.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(payload.count), 0x3E, 0x23, 0x06, 0xF7])
        plain.append(contentsOf: payload)
        return try encryptFrameInternal(plain)
    }

    // MARK: - Inbound Decryption

    /// Decrypts a received `5A A5` V2 wire frame (`LEN + 13` bytes), validating checksum (`serial == 0`)
    /// or 4-byte CBC-MAC + monotonically increasing 32-bit rolling serial (`serial > 0`).
    public func decryptFrame(_ frame: Data) throws -> (plain: Data, counter: UInt32) {
        let bytes = [UInt8](frame)
        guard bytes.count >= 13 else {
            throw NinebotV2CryptoError.frameTooShort(bytes.count)
        }
        guard bytes[0] == 0x5A, bytes[1] == 0xA5 else {
            throw NinebotV2CryptoError.invalidFrameHeader
        }
        let payloadLen = Int(bytes[2])
        guard payloadLen <= Self.maxPayloadLength else {
            throw NinebotV2CryptoError.payloadTooLarge(payloadLen)
        }
        guard bytes.count == payloadLen + 13 else {
            throw NinebotV2CryptoError.invalidFrameHeader
        }

        let tailOffset = bytes.count - 6
        let header = Array(bytes[0..<3])
        let encBody = Array(bytes[3..<tailOffset])
        let lowSerial = (UInt32(bytes[tailOffset + 4]) << 8) | UInt32(bytes[tailOffset + 5])

        var highSerial = rxCounter & 0xFFFF_0000
        if (lowSerial & 0x8000) == 0 && (rxCounter & 0x8000) != 0 {
            guard highSerial < 0xFFFF_0000 else {
                throw NinebotV2CryptoError.serialExhausted
            }
            highSerial &+= 0x1_0000
        }
        let serial = highSerial | lowSerial

        if serial == 0 {
            // Reject downgrade/replayed serial=0 frames once serial mode has begun.
            guard rxCounter == 0 && txCounter == 0 else {
                throw NinebotV2CryptoError.counterZeroDowngrade
            }
            let mask = try NinebotAES128ECB.encryptBlock(Self.seedConstant, key: aesKeyBytes)
            var body = [UInt8](repeating: 0, count: encBody.count)
            for i in 0..<encBody.count {
                body[i] = encBody[i] ^ mask[i % 16]
            }
            let rxSum = UInt16(bytes[tailOffset + 2]) | (UInt16(bytes[tailOffset + 3]) << 8)
            guard Self.preCommChecksum(body) == rxSum else {
                throw NinebotV2CryptoError.checksumMismatch
            }
            return (Data(header + body), 0)
        }

        guard serial > rxCounter else {
            throw NinebotV2CryptoError.staleSerial
        }

        let nonce12 = makeNonce12(serial: serial)
        let decBody = try ctrXOR(encBody, nonce12: nonce12)
        let expectedTag = try cbcMACTag(header: header, body: decBody, nonce12: nonce12)
        let receivedTag = Array(bytes[tailOffset..<(tailOffset + 4)])
        guard constantTimeEqual(receivedTag, expectedTag) else {
            throw NinebotV2CryptoError.macVerificationFailed
        }

        rxCounter = serial
        return (Data(header + decBody), serial)
    }

    // MARK: - Internal Encryption & Offline Mock Vehicle Helpers

    func encryptFrameInternal(_ plain: Data, forcedCounter: UInt32? = nil) throws -> (wire: Data, counter: UInt32) {
        let pt = [UInt8](plain)
        guard pt.count >= 7 else {
            throw NinebotV2CryptoError.frameTooShort(pt.count)
        }
        guard pt[0] == 0x5A, pt[1] == 0xA5 else {
            throw NinebotV2CryptoError.invalidFrameHeader
        }
        let payloadLen = Int(pt[2])
        guard payloadLen <= Self.maxPayloadLength else {
            throw NinebotV2CryptoError.payloadTooLarge(payloadLen)
        }
        guard pt.count == payloadLen + 7 else {
            throw NinebotV2CryptoError.invalidFrameHeader
        }

        let header = Array(pt[0..<3])
        let body = Array(pt[3..<pt.count])

        let serial: UInt32
        if let forcedCounter {
            serial = forcedCounter
        } else {
            let previous = max(txCounter, rxCounter)
            if previous == 0 {
                serial = 0
            } else {
                guard previous < UInt32.max else {
                    throw NinebotV2CryptoError.serialExhausted
                }
                serial = previous + 1
            }
        }

        if serial == 0 {
            let mask = try NinebotAES128ECB.encryptBlock(Self.seedConstant, key: aesKeyBytes)
            var encBody = [UInt8](repeating: 0, count: body.count)
            for i in 0..<body.count {
                encBody[i] = body[i] ^ mask[i % 16]
            }
            let sum = Self.preCommChecksum(body)
            var wire = Data(capacity: pt.count + 6)
            wire.append(contentsOf: header)
            wire.append(contentsOf: encBody)
            wire.append(contentsOf: [0x00, 0x00, UInt8(sum & 0xFF), UInt8((sum >> 8) & 0xFF), 0x00, 0x00])
            return (wire, 0)
        }

        let nonce12 = makeNonce12(serial: serial)
        let encBody = try ctrXOR(body, nonce12: nonce12)
        let tag = try cbcMACTag(header: header, body: body, nonce12: nonce12)

        var wire = Data(capacity: pt.count + 6)
        wire.append(contentsOf: header)
        wire.append(contentsOf: encBody)
        wire.append(contentsOf: tag)
        wire.append(UInt8((serial >> 8) & 0xFF))
        wire.append(UInt8(serial & 0xFF))
        if forcedCounter == nil {
            txCounter = serial
        }
        return (wire, serial)
    }

    /// Synthesizes a vehicle-to-app `0x5B PRE_COMM` response (`serial == 0`) for offline Mock Transport tests.
    public func encryptMockVehiclePreCommResponse(
        sourceBoard: UInt8 = 0x04,
        pairedIndex: UInt8 = 0x01,
        authParam: Data,
        vehicleSN: Data
    ) throws -> Data {
        guard authParam.count == 16 else {
            throw NinebotV2CryptoError.invalidAuthParamLength(authParam.count)
        }
        var payload = Data(capacity: authParam.count + vehicleSN.count)
        payload.append(authParam)
        payload.append(vehicleSN)
        var plain = Data(capacity: 7 + payload.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(payload.count), sourceBoard, 0x3E, 0x5B, pairedIndex])
        plain.append(payload)
        return try encryptFrameInternal(plain, forcedCounter: 0).wire
    }

    /// Synthesizes a vehicle-to-app `0x5C SET_PWD` response (`dst = 0x3E, cmd = 0x5C, idx = statusIndex`) for offline tests.
    /// `statusIndex == 0` indicates vehicle ready / awaiting P button; `statusIndex == 1` indicates P button confirmed.
    public func encryptMockVehicleSetPasswordResponse(
        sourceBoard: UInt8 = 0x04,
        statusIndex: UInt8,
        counter: UInt32
    ) throws -> Data {
        let plain = Data([0x5A, 0xA5, 0x00, sourceBoard, 0x3E, 0x5C, statusIndex])
        return try encryptFrameInternal(plain, forcedCounter: counter).wire
    }

    /// Synthesizes a vehicle-to-app `0x5D AUTH` response (`dst = 0x3E, cmd = 0x5D, idx = authIndex`) for offline tests.
    public func encryptMockVehicleAuthResponse(
        sourceBoard: UInt8 = 0x04,
        authIndex: UInt8 = 0x01,
        counter: UInt32
    ) throws -> Data {
        let plain = Data([0x5A, 0xA5, 0x00, sourceBoard, 0x3E, 0x5D, authIndex])
        return try encryptFrameInternal(plain, forcedCounter: counter).wire
    }

    /// Synthesizes a vehicle-to-app encrypted read response (`dst = 0x3E, cmd = 0x04`) for offline Mock Transport tests.
    public func encryptMockVehicleReadResponse(
        sourceBoard: UInt8,
        register: UInt8,
        payload: Data,
        counter: UInt32
    ) throws -> Data {
        var plain = Data(capacity: 7 + payload.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(payload.count), sourceBoard, 0x3E, 0x04, register])
        plain.append(payload)
        return try encryptFrameInternal(plain, forcedCounter: counter).wire
    }

    /// Synthesizes a TFT-to-app encrypted projection frame (`src = tftBoard, dst = 0x3E, cmd = 0x71`) for offline tests.
    public func encryptMockVehicleTFTFrame(
        sourceBoard: UInt8 = 0x23,
        index: UInt8,
        payload: Data,
        counter: UInt32
    ) throws -> Data {
        var plain = Data(capacity: 7 + payload.count)
        plain.append(contentsOf: [0x5A, 0xA5, UInt8(payload.count), sourceBoard, 0x3E, 0x71, index])
        plain.append(payload)
        return try encryptFrameInternal(plain, forcedCounter: counter).wire
    }

    private func makeNonce12(serial: UInt32) -> [UInt8] {
        [
            UInt8((serial >> 24) & 0xFF),
            UInt8((serial >> 16) & 0xFF),
            UInt8((serial >> 8) & 0xFF),
            UInt8(serial & 0xFF)
        ] + authPrefix8
    }

    private func cbcMACTag(header: [UInt8], body: [UInt8], nonce12: [UInt8]) throws -> [UInt8] {
        guard body.count <= 255 else {
            throw NinebotV2CryptoError.payloadTooLarge(body.count)
        }
        let b0: [UInt8] = [0x59] + nonce12 + [0x00, 0x00, UInt8(body.count)]
        var x = try NinebotAES128ECB.encryptBlock(b0, key: aesKeyBytes)

        var aad = [UInt8](repeating: 0, count: 16)
        aad[0] = header[0]
        aad[1] = header[1]
        aad[2] = header[2]
        for i in 0..<16 { x[i] ^= aad[i] }
        x = try NinebotAES128ECB.encryptBlock(x, key: aesKeyBytes)

        for off in stride(from: 0, to: body.count, by: 16) {
            let end = min(off + 16, body.count)
            for j in 0..<(end - off) {
                x[j] ^= body[off + j]
            }
            x = try NinebotAES128ECB.encryptBlock(x, key: aesKeyBytes)
        }

        let s0 = try NinebotAES128ECB.encryptBlock([0x01] + nonce12 + [0x00, 0x00, 0x00], key: aesKeyBytes)
        return (0..<4).map { x[$0] ^ s0[$0] }
    }

    private func ctrXOR(_ data: [UInt8], nonce12: [UInt8]) throws -> [UInt8] {
        guard !data.isEmpty else { return [] }
        var out = [UInt8](repeating: 0, count: data.count)
        var blockIndex: UInt8 = 1
        for off in stride(from: 0, to: data.count, by: 16) {
            let ks = try NinebotAES128ECB.encryptBlock([0x01] + nonce12 + [0x00, 0x00, blockIndex], key: aesKeyBytes)
            let end = min(off + 16, data.count)
            for j in 0..<(end - off) {
                out[off + j] = data[off + j] ^ ks[j]
            }
            blockIndex &+= 1
        }
        return out
    }
}
