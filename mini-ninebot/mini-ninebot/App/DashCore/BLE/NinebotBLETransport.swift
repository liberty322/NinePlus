// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Standard Nordic UART Service (NUS) UUIDs used by Ninebot BLE modules.
public enum NinebotNUSConstants {
    public static let serviceUUID = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    public static let writeCharacteristicUUID = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
    public static let notifyCharacteristicUUID = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
}

public enum BLEAdapterState: String, Sendable, Equatable {
    case unknown
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
}

public struct BLEDiscoveredDevice: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let rssi: Int
    public let advertisesNUS: Bool
    public let advertisedServiceUUIDs: [String]
    public let manufacturerIDs: [UInt16]

    public init(
        id: String,
        name: String,
        rssi: Int,
        advertisesNUS: Bool,
        advertisedServiceUUIDs: [String] = [],
        manufacturerIDs: [UInt16] = []
    ) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.advertisesNUS = advertisesNUS
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.manufacturerIDs = manufacturerIDs
    }

    /// Heuristic check for Ninebot 14-char alphanumeric SN broadcast names.
    public var looksLikeNinebotSN: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count == 14 && trimmed.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Parsed Xiaoha lithium battery reading if this advertisement matches `HBB...SOCxxx`.
    public var xiaohaReading: XiaohaBatteryReading? {
        XiaohaAdvertisementParser.parse(
            name: name,
            deviceID: id,
            rssi: rssi,
            advertisedServiceUUIDs: advertisedServiceUUIDs
        )
    }
}

/// Platform-agnostic BLE transport protocol so all V2 framing, serialization, timeout,
/// and reconnect logic can be verified 100% offline with `MockBLETransport` in CI/Harness.
public protocol BLETransport: AnyObject {
    var adapterState: BLEAdapterState { get }
    var onAdapterStateChanged: ((BLEAdapterState) -> Void)? { get set }
    var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)? { get set }
    var onConnected: (() -> Void)? { get set }
    var onDisconnected: ((String?) -> Void)? { get set }
    var onNotification: ((Data) -> Void)? { get set }
    var onLog: ((String) -> Void)? { get set }

    func startScan()
    func stopScan()
    func connect(deviceID: String?, snHint: String)
    func disconnect()
    func writeWithoutResponse(_ data: Data)
}

/// Deterministic offline mock transport for unit tests and Harness CI verification.
public final class MockBLETransport: BLETransport {
    public var adapterState: BLEAdapterState = .poweredOn
    public var onAdapterStateChanged: ((BLEAdapterState) -> Void)?
    public var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)?
    public var onConnected: (() -> Void)?
    public var onDisconnected: ((String?) -> Void)?
    public var onNotification: ((Data) -> Void)?
    public var onLog: ((String) -> Void)?

    private let lock = NSLock()
    public private(set) var writtenFrames: [Data] = []
    public private(set) var connectCount: Int = 0
    public private(set) var disconnectCount: Int = 0
    public private(set) var isConnected: Bool = false

    /// Optional hook invoked whenever the client writes a frame (`writeWithoutResponse`).
    public var onWriteHook: ((Data) -> Void)?

    public init() {}

    public func startScan() {}
    public func stopScan() {}

    public func connect(deviceID: String?, snHint: String) {
        lock.withLock {
            connectCount += 1
            isConnected = true
        }
        onConnected?()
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
        lock.withLock {
            writtenFrames.append(data)
        }
        onWriteHook?(data)
    }

    public func simulateNotification(_ chunk: Data) {
        onNotification?(chunk)
    }

    public func simulateUnexpectedDisconnect(reason: String = "模拟蓝牙断链") {
        lock.withLock { isConnected = false }
        onDisconnected?(reason)
    }

    public func clearRecordedWrites() {
        lock.withLock { writtenFrames.removeAll() }
    }
}

/// Offline mock Ninebot V2 scooter responder for Harness/CI verification.
/// Validates `0x5B PRE_COMM -> 0x5D AUTH` handshakes and strictly read-only (`cmd = 0x01`)
/// encrypted requests, replying with authentic V2 frames.
public final class MockNinebotV2VehicleResponder {
    public struct AuditedRequest: Sendable, Equatable {
        public let board: UInt8
        public let command: UInt8
        public let register: UInt8
        public let counter: UInt32
        public let payload: Data

        public var isHandshake: Bool {
            command == 0x5B || command == 0x5D
        }

        public init(
            board: UInt8,
            command: UInt8,
            register: UInt8,
            counter: UInt32,
            payload: Data = Data()
        ) {
            self.board = board
            self.command = command
            self.register = register
            self.counter = counter
            self.payload = payload
        }
    }

    private let bleName: String
    private let snData: Data
    private let bleKeyData: Data
    private let lock = NSLock()
    private let txLock = NSLock()
    private var sessionCipher: NinebotV2SessionCipher?
    private var lastVehicleCounter: UInt32 = 1

    public var authParamToReturn: Data = Data([
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F
    ])
    public var preCommIndexToReturn: UInt8 = 1
    public var authIndexToReturn: UInt8 = 1
    public var corruptAuthMAC: Bool = false
    public var splitAuthIntoChunks: Int = 1
    public var dropRegisters: Set<UInt16> = [] // (UInt16(board) << 8) | UInt16(register)
    public var dropAllRequests: Bool = false
    public var dropTFTProjectionCommands: Bool = false
    public var tftAckPayload: Data = Data()
    public var corruptNextMACCount: Int = 0
    public var registerValues: [UInt16: Data] = [:] // (board<<8)|reg -> payload
    public private(set) var auditedRequests: [AuditedRequest] = []
    public private(set) var seenCountersPerSession: [[UInt32]] = []
    public private(set) var maxConcurrentInFlightObserved: Int = 0

    public init(sn: String, bleKeyHex: String, bleName: String? = nil) throws {
        guard let snBytes = sn.data(using: .ascii),
              let keyBytes = Data(ninebotHexString: bleKeyHex),
              (keyBytes.count == 16 || keyBytes.count == 32) else {
            throw NinebotV2CryptoError.invalidKeyLength(0)
        }
        self.bleName = bleName ?? sn
        self.snData = snBytes
        self.bleKeyData = keyBytes
    }

    public func setRegister(board: UInt8, register: UInt8, uint16LE value: UInt16) {
        let key = (UInt16(board) << 8) | UInt16(register)
        lock.withLock {
            registerValues[key] = Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
        }
    }

    public func setRegister(board: UInt8, register: UInt8, int16LE value: Int16) {
        setRegister(board: board, register: register, uint16LE: UInt16(bitPattern: value))
    }

    public func setRawRegister(board: UInt8, register: UInt8, data: Data) {
        let key = (UInt16(board) << 8) | UInt16(register)
        lock.withLock {
            registerValues[key] = data
        }
    }

    public func dropRegister(board: UInt8, register: UInt8) {
        let key = (UInt16(board) << 8) | UInt16(register)
        _ = lock.withLock { dropRegisters.insert(key) }
    }

    public func attach(to transport: MockBLETransport) {
        transport.onWriteHook = { [weak self, weak transport] wire in
            guard let self, let transport else { return }
            self.handleIncomingWire(wire, transport: transport)
        }
    }

    /// Injects an unsolicited TFT `0x23:0x71 idx=0x30` keepalive inquiry from the mock vehicle.
    public func injectTFTKeepaliveInquiry(
        to transport: MockBLETransport,
        board: UInt8 = 0x23,
        payload: Data = Data()
    ) {
        txLock.withLock {
            let pair: (NinebotV2SessionCipher, UInt32)? = lock.withLock {
                guard let c = sessionCipher else { return nil }
                let nextCtr = max(c.rxCounter, max(c.txCounter, lastVehicleCounter)) + 1
                lastVehicleCounter = nextCtr
                return (c, nextCtr)
            }
            guard let (activeCipher, ctr) = pair,
                  let wire = try? activeCipher.encryptMockVehicleTFTFrame(
                    sourceBoard: board,
                    index: 0x30,
                    payload: payload,
                    counter: ctr
                  ) else { return }
            transport.simulateNotification(wire)
        }
    }

    /// Injects an unsolicited TFT `0x23:0x71 idx=0xFF data=[0x00]` dashboard exit notification.
    public func injectTFTDashboardExit(
        to transport: MockBLETransport,
        board: UInt8 = 0x23,
        payload: Data = Data([0x00])
    ) {
        txLock.withLock {
            let pair: (NinebotV2SessionCipher, UInt32)? = lock.withLock {
                guard let c = sessionCipher else { return nil }
                let nextCtr = max(c.rxCounter, max(c.txCounter, lastVehicleCounter)) + 1
                lastVehicleCounter = nextCtr
                return (c, nextCtr)
            }
            guard let (activeCipher, ctr) = pair,
                  let wire = try? activeCipher.encryptMockVehicleTFTFrame(
                    sourceBoard: board,
                    index: 0xFF,
                    payload: payload,
                    counter: ctr
                  ) else { return }
            transport.simulateNotification(wire)
        }
    }

    private func deliver(_ frame: Data, chunks: Int, to transport: MockBLETransport) {
        let count = max(1, chunks)
        let step = max(1, frame.count / count)
        var idx = 0
        while idx < frame.count {
            let end = (idx + step >= frame.count || idx / step == count - 1) ? frame.count : (idx + step)
            transport.simulateNotification(Data(frame[idx..<end]))
            idx = end
        }
    }

    private func handleIncomingWire(_ wire: Data, transport: MockBLETransport) {
        let bytes = [UInt8](wire)
        guard bytes.count >= 13, bytes[0] == 0x5A, bytes[1] == 0xA5 else { return }
        let lowSerial = (UInt16(bytes[bytes.count - 2]) << 8) | UInt16(bytes[bytes.count - 1])

        // 0x5B PRE_COMM (`serial == 0`)
        if lowSerial == 0 {
            let preCommCipher = NinebotV2SessionCipher()
            preCommCipher.configurePreComm(bleName: bleName)
            guard let (plain, _) = try? preCommCipher.decryptFrame(wire) else { return }
            let p = [UInt8](plain)
            guard p.count >= 7, p[5] == 0x5B else { return }

            let (pairedIdx, authParam, chunks): (UInt8, Data, Int) = lock.withLock {
                auditedRequests.append(AuditedRequest(board: p[4], command: p[5], register: p[6], counter: 0))
                seenCountersPerSession.append([])
                let nextCipher = NinebotV2SessionCipher()
                try? nextCipher.activateAuthSession(bleKey: bleKeyData, authParam: authParamToReturn)
                sessionCipher = nextCipher
                lastVehicleCounter = 1
                return (preCommIndexToReturn, authParamToReturn, splitAuthIntoChunks)
            }

            guard let resp5B = try? preCommCipher.encryptMockVehiclePreCommResponse(
                sourceBoard: p[4],
                pairedIndex: pairedIdx,
                authParam: authParam,
                vehicleSN: snData
            ) else { return }
            deliver(resp5B, chunks: chunks, to: transport)
            return
        }

        // Serial > 0: 0x5D AUTH, 0x01 telemetry read, or 0x71 TFT projection
        let activeCipher: NinebotV2SessionCipher? = lock.withLock { sessionCipher }
        guard let activeCipher, let (plain, ctr) = try? activeCipher.decryptFrame(wire) else { return }
        let p = [UInt8](plain)
        guard p.count >= 7 else { return }
        let lenByte = Int(p[2])
        guard 7 + lenByte <= p.count else { return }
        let reqPayload = Data(p[7..<(7 + lenByte)])
        let board = p[4]
        let cmd = p[5]
        let reg = p[6]

        if cmd == 0x5D {
            txLock.withLock {
                let (authIdx, badMAC, chunks, replyCtr): (UInt8, Bool, Int, UInt32) = lock.withLock {
                    auditedRequests.append(AuditedRequest(board: board, command: cmd, register: reg, counter: ctr, payload: reqPayload))
                    if !seenCountersPerSession.isEmpty {
                        seenCountersPerSession[seenCountersPerSession.count - 1].append(ctr)
                    }
                    let rc = max(ctr, lastVehicleCounter + 1)
                    lastVehicleCounter = rc
                    return (authIndexToReturn, corruptAuthMAC, splitAuthIntoChunks, rc)
                }
                guard var resp5D = try? activeCipher.encryptMockVehicleAuthResponse(
                    sourceBoard: board,
                    authIndex: authIdx,
                    counter: replyCtr
                ) else { return }
                if badMAC && resp5D.count >= 6 {
                    resp5D[resp5D.count - 4] ^= 0xFF
                }
                deliver(resp5D, chunks: chunks, to: transport)
            }
            return
        }

        let key = (UInt16(board) << 8) | UInt16(reg)

        if cmd == 0x71 {
            txLock.withLock {
                let tftDecision: (reply: Bool, ackPayload: Data, corruptMAC: Bool, replyCtr: UInt32) = lock.withLock {
                    auditedRequests.append(AuditedRequest(
                        board: board,
                        command: cmd,
                        register: reg,
                        counter: ctr,
                        payload: reqPayload
                    ))
                    if !seenCountersPerSession.isEmpty {
                        seenCountersPerSession[seenCountersPerSession.count - 1].append(ctr)
                    }
                    maxConcurrentInFlightObserved = max(maxConcurrentInFlightObserved, 1)
                    guard reg == 0x00, !dropAllRequests, !dropTFTProjectionCommands else {
                        return (false, Data(), false, ctr)
                    }
                    let corrupt: Bool
                    if corruptNextMACCount > 0 {
                        corruptNextMACCount -= 1
                        corrupt = true
                    } else {
                        corrupt = false
                    }
                    let rc = max(ctr, lastVehicleCounter + 1)
                    lastVehicleCounter = rc
                    return (true, tftAckPayload, corrupt, rc)
                }
                guard tftDecision.reply,
                      var respWire = try? activeCipher.encryptMockVehicleTFTFrame(
                        sourceBoard: board,
                        index: reg,
                        payload: tftDecision.ackPayload,
                        counter: tftDecision.replyCtr
                      ) else { return }
                if tftDecision.corruptMAC && respWire.count >= 6 {
                    respWire[respWire.count - 4] ^= 0xFF
                }
                transport.simulateNotification(respWire)
            }
            return
        }

        txLock.withLock {
            let decision: (drop: Bool, corruptMAC: Bool, payload: Data, replyCtr: UInt32) = lock.withLock {
                auditedRequests.append(AuditedRequest(
                    board: board,
                    command: cmd,
                    register: reg,
                    counter: ctr,
                    payload: reqPayload
                ))
                if !seenCountersPerSession.isEmpty {
                    seenCountersPerSession[seenCountersPerSession.count - 1].append(ctr)
                }
                maxConcurrentInFlightObserved = max(maxConcurrentInFlightObserved, 1)
                if dropAllRequests || dropRegisters.contains(key) {
                    return (true, false, Data(), ctr)
                }
                let corrupt: Bool
                if corruptNextMACCount > 0 {
                    corruptNextMACCount -= 1
                    corrupt = true
                } else {
                    corrupt = false
                }
                let rc = max(ctr, lastVehicleCounter + 1)
                lastVehicleCounter = rc
                let requestedLen = max(2, Int(reqPayload.first ?? 2))
                let val = registerValues[key] ?? Data(repeating: 0x00, count: requestedLen)
                return (false, corrupt, val, rc)
            }

            if decision.drop { return }
            guard var respWire = try? activeCipher.encryptMockVehicleReadResponse(
                sourceBoard: board,
                register: reg,
                payload: decision.payload,
                counter: decision.replyCtr
            ) else { return }

            if decision.corruptMAC && respWire.count >= 6 {
                respWire[respWire.count - 4] ^= 0xFF
            }
            transport.simulateNotification(respWire)
        }
    }
}
