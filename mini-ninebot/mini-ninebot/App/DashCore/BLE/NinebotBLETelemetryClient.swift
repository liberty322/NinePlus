// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

public enum NinebotBLEConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case authenticating
    case connected(sn: String, pn: String)
    case reconnecting(attempt: Int, reason: String)
    case keyInvalid(message: String)
    case error(message: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var statusText: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "正在连接蓝牙…"
        case .authenticating: return "正在验证车辆连接…"
        case .connected(let sn, _): return "已连接（\(sn)）"
        case .reconnecting(let attempt, let reason): return "重连中（第 \(attempt) 次：\(reason)）"
        case .keyInvalid(let message): return message
        case .error(let message): return message
        }
    }
}

/// Serial (max 1 in-flight request) Ninebot BLE telemetry client with strictly read-only V2 telemetry
/// (`0x5B PRE_COMM -> 0x5D AUTH -> cmd = 0x01`) and an opt-in, strictly whitelisted TFT projection channel (`dst = 0x23, cmd = 0x71`).
///
/// Guarantees:
/// - Default mode (TFT projection trigger OFF) ONLY transmits `0x5B` / `0x5D` auth frames and `cmd = 0x01` reads.
/// - NEVER implements or transmits `SET_PWD (0x5C)` or any vehicle-control / parameter-write command.
/// - Opt-in TFT projection mode ONLY transmits closed-whitelist `0x23:0x71` screen frames (`00/30/FF`),
///   never touching DIS/BLE/VCU control registers.
/// - Enforces at most 1 in-flight request at all times so V2 rolling session serials never reorder.
/// - High-frequency polling (speed + power) interleaved with low-frequency registers.
/// - Single register timeout/failure degrades only that field to `nil` (`--`) with cooldown.
/// - Consecutive global timeouts or MAC errors trigger clean disconnect + counter reset + reconnect.
/// - Unpaired vehicle (`0x5B idx=0`) or rejected key (`0x5D idx!=1`) immediately halts auto-reconnect.
public final class NinebotBLETelemetryClient {
    public struct TimingConfig: Sendable {
        public var authTimeoutSec: TimeInterval
        public var requestTimeoutSec: TimeInterval
        public var pollIntervalSec: TimeInterval
        public var registerCooldownSec: TimeInterval
        public var maxRegisterCooldownSec: TimeInterval
        public var maxConsecutiveTimeouts: Int
        public var maxConsecutiveMACErrors: Int
        public var reconnectBaseDelaySec: TimeInterval
        public var reconnectMaxDelaySec: TimeInterval
        public var tftCommandTimeoutSec: TimeInterval
        public var tftRetryDelaySec: TimeInterval
        public var tftMaxStartAttempts: Int

        public static let standard = TimingConfig(
            authTimeoutSec: 2.5,
            requestTimeoutSec: 0.45,
            pollIntervalSec: 0.040,
            registerCooldownSec: 15.0,
            maxRegisterCooldownSec: 300.0,
            maxConsecutiveTimeouts: 4,
            maxConsecutiveMACErrors: 2,
            reconnectBaseDelaySec: 2.0,
            reconnectMaxDelaySec: 15.0,
            tftCommandTimeoutSec: 1.5,
            tftRetryDelaySec: 1.5,
            tftMaxStartAttempts: 3
        )

        public init(
            authTimeoutSec: TimeInterval = 2.5,
            requestTimeoutSec: TimeInterval = 0.45,
            pollIntervalSec: TimeInterval = 0.040,
            registerCooldownSec: TimeInterval = 15.0,
            maxRegisterCooldownSec: TimeInterval = 300.0,
            maxConsecutiveTimeouts: Int = 4,
            maxConsecutiveMACErrors: Int = 2,
            reconnectBaseDelaySec: TimeInterval = 2.0,
            reconnectMaxDelaySec: TimeInterval = 15.0,
            tftCommandTimeoutSec: TimeInterval = 1.5,
            tftRetryDelaySec: TimeInterval = 1.5,
            tftMaxStartAttempts: Int = 3
        ) {
            self.authTimeoutSec = authTimeoutSec
            self.requestTimeoutSec = requestTimeoutSec
            self.pollIntervalSec = pollIntervalSec
            self.registerCooldownSec = registerCooldownSec
            self.maxRegisterCooldownSec = max(registerCooldownSec, maxRegisterCooldownSec)
            self.maxConsecutiveTimeouts = maxConsecutiveTimeouts
            self.maxConsecutiveMACErrors = maxConsecutiveMACErrors
            self.reconnectBaseDelaySec = reconnectBaseDelaySec
            self.reconnectMaxDelaySec = reconnectMaxDelaySec
            self.tftCommandTimeoutSec = max(0.05, tftCommandTimeoutSec)
            self.tftRetryDelaySec = max(0.05, tftRetryDelaySec)
            self.tftMaxStartAttempts = max(1, tftMaxStartAttempts)
        }
    }

    private struct InFlightRequest {
        let field: NinebotTelemetryField
        let spec: NinebotRegisterSpec
        let counter: UInt32
        let sentAt: TimeInterval
        let voltageScale: Double
        let voltageLabel: String?
        let voltageCandidateIndex: Int?
    }

    private struct InFlightProjectionCommand {
        let command: NinebotTFTProjectionCommand
        let tftBoard: UInt8
        let counter: UInt32
        let attempt: Int
        let maxAttempts: Int
        let sentAt: TimeInterval
    }

    private enum InFlightTask {
        case telemetryRead(InFlightRequest)
        case projectionCommand(InFlightProjectionCommand)
    }

    private enum HandshakePhase {
        case idle
        case awaitingPreComm
        case awaitingAuth
        case authenticated
    }

    private struct PendingProjectionCommand {
        let command: NinebotTFTProjectionCommand
        let attempt: Int
        let maxAttempts: Int
    }

    private let transport: BLETransport
    private let sessionFactory: (NinebotBLECredentials) throws -> NinebotReadOnlySessionProtocol
    private let timing: TimingConfig
    private let queue = DispatchQueue(label: "NinebotDash.ble.client", qos: .userInitiated)
    private let stateLock = NSLock()

    private let framer = NinebotFrameAccumulator()
    private var session: NinebotReadOnlySessionProtocol?
    private var activeCredentials: NinebotBLECredentials?
    private var activeProfile: NinebotVehicleProfile = .defaultTwoWheeler

    private var userWantsConnection = false
    private var handshakePhase: HandshakePhase = .idle
    private var isReconnectingDisconnect = false
    private var inFlight: InFlightTask?
    private var timeoutWorkItem: DispatchWorkItem?
    private var nextPollWorkItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var tftRetryWorkItem: DispatchWorkItem?

    // Opt-in experimental BLE TFT projection trigger (`0x23:0x71`) state (default OFF -> 100% read-only)
    private var tftProjectionEnabled = false
    private var tftProjectionDefaultMode: NinebotTFTProjectionMode = .simpleNavi
    private var activeProjectionMode: NinebotTFTProjectionMode?
    private var activeSessionKeepaliveReplies = 0
    private var dashboardExitedProjection = false
    private var pendingProjectionCommands: [PendingProjectionCommand] = []

    private var consecutiveTimeouts = 0
    private var consecutiveMACErrors = 0
    private var consecutiveAuthMACErrors = 0
    private var reconnectAttempt = 0
    private var highFreqStep = 0
    private var lowFreqIndex = 0
    private var pollsSinceLastLowFreq = 0
    private var externalControllerYieldMode = false

    /// When an external motor controller actively owns real-time speed & power, throttle Ninebot
    /// BLE polling to low-frequency background keepalive (~1.2s, skipping speed/power reads) so
    /// 2.4 GHz BLE airtime is freed for the external controller while preserving TFT auto-open,
    /// lock/power state, BMS SOC, and range.
    public func setExternalControllerYieldMode(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, self.externalControllerYieldMode != enabled else { return }
            self.externalControllerYieldMode = enabled
            if enabled {
                self.emitLog("外接控制器已接管车速与功率，九号蓝牙自动降频保活（保留自动开屏、锁车状态与原车电量/续航）")
            } else {
                self.emitLog("外接控制器已离线或关闭车速接管，九号蓝牙恢复高频遥测轮询")
                if self.userWantsConnection && self.session?.isAuthenticated == true && self.inFlight == nil {
                    self.nextPollWorkItem?.cancel()
                    self.nextPollWorkItem = nil
                    self.sendNextPollIfIdleOnQueue()
                }
            }
        }
    }

    private var perFieldFailCounts: [NinebotTelemetryField: Int] = [:]
    private var perFieldCooldownUntil: [NinebotTelemetryField: TimeInterval] = [:]
    private var everSucceededFields: Set<NinebotTelemetryField> = []
    private var voltageProbeIndex: Int = 0
    private var lockedVoltageCandidateIndex: Int?
    private var lastSpeedSuccessUptime: TimeInterval = 0
    private var speedWindowStart: TimeInterval = 0
    private var speedWindowCount: Int = 0

    private let lowFreqOrder: [NinebotTelemetryField] = [
        .battery, .voltage, .disStatus, .remainingRange, .estimatedRange,
        .tripDistance, .tripDuration, .tirePressure, .tripMaxSpeed, .tripAvgSpeed, .mainPower
    ]

    private var _state: NinebotBLEConnectionState = .disconnected
    private var _telemetry = VehicleBLETelemetry()
    private var _tftProjectionState: NinebotTFTProjectionState = .idle
    private var _tftProjectionStats = NinebotTFTProjectionStats()
    private var _successfulReads: UInt64 = 0
    private var _failedReads: UInt64 = 0
    private var _measuredSpeedHz: Double = 0

    public var onStateChanged: ((NinebotBLEConnectionState) -> Void)?
    public var onTelemetryUpdated: ((VehicleBLETelemetry) -> Void)?
    public var onTFTProjectionStateChanged: ((NinebotTFTProjectionState) -> Void)?
    public var onTFTDashboardExited: (() -> Void)?
    public var onLog: ((String) -> Void)?

    public var state: NinebotBLEConnectionState {
        stateLock.withLock { _state }
    }

    public var telemetry: VehicleBLETelemetry {
        stateLock.withLock { _telemetry }
    }

    public var tftProjectionState: NinebotTFTProjectionState {
        stateLock.withLock { _tftProjectionState }
    }

    public var tftProjectionStats: NinebotTFTProjectionStats {
        stateLock.withLock { _tftProjectionStats }
    }

    public var readStats: (ok: UInt64, fail: UInt64) {
        stateLock.withLock { (_successfulReads, _failedReads) }
    }

    public var speedPollHz: Double {
        stateLock.withLock { _measuredSpeedHz }
    }

    public init(
        transport: BLETransport,
        timing: TimingConfig = .standard,
        sessionFactory: @escaping (NinebotBLECredentials) throws -> NinebotReadOnlySessionProtocol = { creds in
            guard creds.protocolKind == .v2Auth else {
                throw NinebotV2CryptoError.invalidFrameHeader
            }
            guard let bleKey = creds.bleKeyData else {
                throw NinebotV2CryptoError.invalidKeyLength(0)
            }
            return try NinebotV2ReadOnlySession(bleName: creds.effectiveBLEName, sn: creds.sn, bleKey: bleKey)
        }
    ) {
        self.transport = transport
        self.timing = timing
        self.sessionFactory = sessionFactory
        wireTransportCallbacks()
    }

    deinit {
        disconnect()
    }

    public func updateProfile(_ profile: NinebotVehicleProfile) {
        queue.async { [weak self] in
            guard let self else { return }
            let powerModeChanged = self.activeProfile.powerDecodingMode != profile.powerDecodingMode
            self.activeProfile = profile
            self.perFieldFailCounts.removeAll()
            self.perFieldCooldownUntil.removeAll()
            self.everSucceededFields.removeAll()
            self.voltageProbeIndex = 0
            self.lockedVoltageCandidateIndex = nil
            if powerModeChanged {
                let updated = self.stateLock.withLock { () -> VehicleBLETelemetry in
                    self._telemetry.clearPowerReadings()
                    return self._telemetry
                }
                self.onTelemetryUpdated?(updated)
            }
        }
    }

    /// Updates the in-memory preferred peripheral UUID / MAC after authentication succeeds so
    /// subsequent auto-reconnects in the same session also skip scanning.
    public func updatePreferredPeripheralID(_ peripheralID: String?) {
        queue.async { [weak self] in
            guard var creds = self?.activeCredentials else { return }
            creds.preferredPeripheralID = peripheralID
            self?.activeCredentials = creds
        }
    }

    public func connect(credentials: NinebotBLECredentials, profile: NinebotVehicleProfile) {
        queue.async { [weak self] in
            guard let self else { return }
            guard credentials.protocolKind.isImplemented else {
                self.setState(.error(message: "当前连接模式暂未开放，请使用标准模式"))
                return
            }
            guard credentials.isConfigured else {
                self.setState(.error(message: "请先配置有效的车辆 SN 和 32 位或 64 位十六进制离线凭证"))
                return
            }

            self.cancelTimers()
            self.activeCredentials = credentials
            self.activeProfile = profile
            self.userWantsConnection = true
            self.reconnectAttempt = 0
            self.consecutiveTimeouts = 0
            self.consecutiveMACErrors = 0
            self.consecutiveAuthMACErrors = 0
            self.perFieldFailCounts.removeAll()
            self.perFieldCooldownUntil.removeAll()
            self.everSucceededFields.removeAll()
            self.voltageProbeIndex = 0
            self.lockedVoltageCandidateIndex = nil
            self.lastSpeedSuccessUptime = 0
            self.speedWindowStart = 0
            self.speedWindowCount = 0
            let cleared = self.stateLock.withLock { () -> VehicleBLETelemetry in
                self._telemetry.clearLiveReadings()
                self._measuredSpeedHz = 0
                return self._telemetry
            }
            self.onTelemetryUpdated?(cleared)

            do {
                self.session = try self.sessionFactory(credentials)
            } catch {
                self.userWantsConnection = false
                self.setState(.error(message: "蓝牙会话初始化失败，请检查离线凭证"))
                self.emitLog("创建 BLE 会话失败：\(error.localizedDescription)")
                return
            }

            self.framer.reset()
            self.inFlight = nil
            self.handshakePhase = .idle
            self.isReconnectingDisconnect = false
            self.resetTFTProjectionSessionOnQueue()
            self.setState(.connecting)
            self.emitLog("正在连接九号 BLE：SN=\(credentials.sn) · 密钥=\(credentials.maskedBLEKey) · 协议=V2(0x5B/0x5D)")
            self.transport.connect(deviceID: credentials.preferredPeripheralID, snHint: credentials.sn)
        }
    }

    public func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.userWantsConnection = false
            self.cancelTimers()
            self.framer.reset()
            self.session?.reset()
            self.inFlight = nil
            self.handshakePhase = .idle
            self.isReconnectingDisconnect = false
            self.resetTFTProjectionSessionOnQueue()
            self.lastSpeedSuccessUptime = 0
            self.speedWindowStart = 0
            self.speedWindowCount = 0
            self.everSucceededFields.removeAll()
            self.voltageProbeIndex = 0
            self.lockedVoltageCandidateIndex = nil
            let cleared = self.stateLock.withLock { () -> VehicleBLETelemetry in
                self._telemetry.clearLiveReadings()
                self._measuredSpeedHz = 0
                return self._telemetry
            }
            self.onTelemetryUpdated?(cleared)
            self.transport.disconnect()
            self.setState(.disconnected)
            self.emitLog("已主动断开九号 BLE 连接")
        }
    }

    /// Configures the opt-in experimental BLE TFT projection trigger (`0x23:0x71`, default OFF).
    public func configureTFTProjection(enabled: Bool, mode: NinebotTFTProjectionMode) {
        queue.async { [weak self] in
            guard let self else { return }
            self.tftProjectionEnabled = enabled
            self.tftProjectionDefaultMode = mode
            if !enabled {
                self.tftRetryWorkItem?.cancel()
                self.tftRetryWorkItem = nil
                self.pendingProjectionCommands.removeAll()
                self.dashboardExitedProjection = false
                self.activeProjectionMode = nil
                self.activeSessionKeepaliveReplies = 0
                if self.stateLock.withLock({ self._tftProjectionState }) != .idle {
                    self.setTFTProjectionState(.idle)
                }
            }
        }
    }

    /// Enqueues a whitelisted TFT projection start command (`0x23:0x71 idx=0x00 data=[0x02|0x01]`).
    /// Safe to call anytime; only transmits when `tftProjectionEnabled == true` and V2 session is authenticated.
    public func requestTFTProjectionStart(
        mode: NinebotTFTProjectionMode? = nil,
        resetDashboardExit: Bool = true
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.tftProjectionEnabled else {
                self.emitLog("BLE 0x23:0x71 实验开屏开关未开启，已跳过开屏指令")
                return
            }
            if resetDashboardExit {
                self.dashboardExitedProjection = false
            } else if self.dashboardExitedProjection {
                self.emitLog("本轮车机端已手动退出投屏，不再自动重发 0x23:0x71 开屏")
                return
            }
            guard self.userWantsConnection, self.session?.isAuthenticated == true else {
                self.emitLog("BLE 尚未完成 V2 认证，待认证通过后再下发 0x23:0x71 开屏")
                return
            }
            let targetMode = mode ?? self.tftProjectionDefaultMode
            self.tftRetryWorkItem?.cancel()
            self.tftRetryWorkItem = nil
            self.enqueueProjectionCommandOnQueue(
                .start(targetMode),
                front: false,
                attempt: 1,
                maxAttempts: self.timing.tftMaxStartAttempts
            )
        }
    }

    /// Enqueues a whitelisted TFT projection graceful stop command (`0x23:0x71 idx=0x00 data=[0x00]`).
    public func requestTFTProjectionStop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.tftRetryWorkItem?.cancel()
            self.tftRetryWorkItem = nil
            self.pendingProjectionCommands.removeAll { pending in
                if case .start = pending.command { return true }
                return false
            }
            guard self.tftProjectionEnabled else { return }
            guard self.userWantsConnection, self.session?.isAuthenticated == true else {
                self.setTFTProjectionState(.idle)
                return
            }
            self.enqueueProjectionCommandOnQueue(.stop, front: false, attempt: 1, maxAttempts: 1)
        }
    }

    public func resetTripPeaks() {
        stateLock.withLock {
            _telemetry.peakPowerWatts = 0
            _telemetry.peakRegenWatts = 0
        }
    }

    /// Synchronous barrier used by unit tests to flush queued state-machine events deterministically.
    public func syncBarrier() {
        queue.sync {}
    }

    // MARK: - Transport Callbacks

    private func wireTransportCallbacks() {
        transport.onConnected = { [weak self] in
            self?.queue.async { self?.handleConnectedOnQueue() }
        }
        transport.onDisconnected = { [weak self] reason in
            self?.queue.async { self?.handleDisconnectedOnQueue(reason: reason) }
        }
        transport.onNotification = { [weak self] chunk in
            self?.queue.async { self?.handleNotificationOnQueue(chunk) }
        }
        transport.onLog = { [weak self] msg in
            self?.emitLog(msg)
        }
    }

    private func handleConnectedOnQueue() {
        guard userWantsConnection, let session else { return }
        cancelTimers()
        framer.reset()
        session.reset()
        inFlight = nil
        handshakePhase = .awaitingPreComm
        isReconnectingDisconnect = false
        consecutiveTimeouts = 0
        consecutiveMACErrors = 0
        lastSpeedSuccessUptime = 0
        speedWindowStart = 0
        speedWindowCount = 0

        do {
            let preComm5B = try session.makePreCommChallenge(bleBoard: activeProfile.bleBoard)
            setState(.authenticating)
            emitLog("蓝牙已建链，发送 V2 0x5B 预通信请求帧（\(preComm5B.count)B，bleBoard=0x\(String(format: "%02X", activeProfile.bleBoard))）")
            transport.writeWithoutResponse(preComm5B)
            scheduleTimeout(seconds: timing.authTimeoutSec) { [weak self] in
                self?.handleAuthTimeoutOnQueue()
            }
        } catch {
            emitLog("构造 V2 0x5B 预通信帧失败：\(error.localizedDescription)")
            userWantsConnection = false
            handshakePhase = .idle
            setState(.error(message: "连接验证启动失败，请检查离线凭证"))
            transport.disconnect()
        }
    }

    private func handleDisconnectedOnQueue(reason: String?) {
        if isReconnectingDisconnect {
            isReconnectingDisconnect = false
            return
        }
        cancelTimers()
        framer.reset()
        session?.reset()
        inFlight = nil
        handshakePhase = .idle
        resetTFTProjectionSessionOnQueue()
        lastSpeedSuccessUptime = 0
        speedWindowStart = 0
        speedWindowCount = 0
        let cleared = stateLock.withLock { () -> VehicleBLETelemetry in
            _telemetry.clearLiveReadings()
            _measuredSpeedHz = 0
            return _telemetry
        }
        onTelemetryUpdated?(cleared)

        let cur = state
        if case .keyInvalid = cur {
            return
        }
        guard userWantsConnection else {
            if cur != .disconnected {
                setState(.disconnected)
            }
            return
        }
        scheduleReconnectOnQueue(reason: reason ?? "连接中断")
    }

    private func handleNotificationOnQueue(_ chunk: Data) {
        framer.append(chunk)
        while let frame = framer.extractNextFrame() {
            switch handshakePhase {
            case .awaitingPreComm:
                handlePreCommFrameOnQueue(frame)
            case .awaitingAuth:
                handleAuthFrameOnQueue(frame)
            case .authenticated:
                handleEncryptedFrameOnQueue(frame)
            case .idle:
                break
            }
        }
    }

    private func handlePreCommFrameOnQueue(_ frame: Data) {
        guard let session else { return }
        cancelTimeoutTimer()

        do {
            let auth5D = try session.handlePreCommResponse(frame, bleBoard: activeProfile.bleBoard)
            handshakePhase = .awaitingAuth
            let diagSuffix = session.lastAuthDiagnosticSummary.map { " | \($0)" } ?? ""
            emitLog("收到 V2 0x5B 预通信参数，发送 0x5D 认证帧（\(auth5D.count)B）\(diagSuffix)")
            transport.writeWithoutResponse(auth5D)
            scheduleTimeout(seconds: timing.authTimeoutSec) { [weak self] in
                self?.handleAuthTimeoutOnQueue()
            }
        } catch let err as NinebotV2CryptoError {
            let diagSuffix = session.lastAuthDiagnosticSummary.map { " | 0x5B摘要：\($0)" } ?? ""
            if case .vehicleNotPaired = err {
                // Vehicle reports no V2 key paired (`idx == 0`); never send 0x5C and never loop retries.
                userWantsConnection = false
                handshakePhase = .idle
                cancelTimers()
                let msg = "车辆尚未完成蓝牙配对，无法进行只读验证"
                setState(.keyInvalid(message: msg))
                emitLog("0x5B 预通信拒绝：\(err.localizedDescription)\(diagSuffix)，已停止自动重连")
                transport.disconnect()
                return
            }
            emitLog("0x5B 预通信校验失败：\(err.localizedDescription)\(diagSuffix)")
            forceReconnectOnQueue(reason: "车辆验证未通过")
        } catch {
            let diagSuffix = session.lastAuthDiagnosticSummary.map { " | 0x5B摘要：\($0)" } ?? ""
            emitLog("0x5B 预通信异常：\(error.localizedDescription)\(diagSuffix)")
            forceReconnectOnQueue(reason: "车辆验证异常")
        }
    }

    private func handleAuthFrameOnQueue(_ frame: Data) {
        guard let session else { return }
        cancelTimeoutTimer()

        do {
            let info = try session.handleAuthResponse(frame, bleBoard: activeProfile.bleBoard)
            handshakePhase = .authenticated
            reconnectAttempt = 0
            consecutiveTimeouts = 0
            consecutiveMACErrors = 0
            consecutiveAuthMACErrors = 0
            setState(.connected(sn: info.sn.isEmpty ? (activeCredentials?.sn ?? "") : info.sn, pn: ""))
            let diagSuffix = info.diagnosticSummary.isEmpty ? "" : " | \(info.diagnosticSummary)"
            emitLog("V2 0x5D 认证通过！SN=\(info.sn)，已切换加密只读会话\(diagSuffix)")
            sendNextPollIfIdleOnQueue()
        } catch let err as NinebotV2CryptoError {
            let diagSuffix = session.lastAuthDiagnosticSummary.map { " | 0x5D摘要：\($0)" } ?? ""
            if case .authRejected = err {
                userWantsConnection = false
                handshakePhase = .idle
                cancelTimers()
                let msg = "离线蓝牙凭证与车辆不匹配，请核对后重新导入"
                setState(.keyInvalid(message: msg))
                emitLog("0x5D 认证拒绝：\(err.localizedDescription)\(diagSuffix)，已停止自动重连")
                transport.disconnect()
                return
            }
            if case .macVerificationFailed = err {
                consecutiveAuthMACErrors += 1
                if consecutiveAuthMACErrors >= 2 {
                    userWantsConnection = false
                    handshakePhase = .idle
                    cancelTimers()
                    let msg = "离线蓝牙凭证与车辆不匹配，请核对后重新导入"
                    setState(.keyInvalid(message: msg))
                    emitLog("0x5D 连续 MAC 校验失败（第 \(consecutiveAuthMACErrors) 次），判定凭证不匹配并停止重连\(diagSuffix)")
                    transport.disconnect()
                    return
                }
            }
            emitLog("0x5D 认证校验失败：\(err.localizedDescription)\(diagSuffix)")
            forceReconnectOnQueue(reason: "车辆验证未通过")
        } catch {
            let diagSuffix = session.lastAuthDiagnosticSummary.map { " | 0x5D摘要：\($0)" } ?? ""
            emitLog("0x5D 认证异常：\(error.localizedDescription)\(diagSuffix)")
            forceReconnectOnQueue(reason: "车辆验证异常")
        }
    }

    private func handleEncryptedFrameOnQueue(_ frame: Data) {
        guard let session else { return }
        do {
            let resp = try session.parseEncryptedResponse(frame)
            consecutiveMACErrors = 0

            // Intercept TFT projection frames (`src == tftBoard && cmd == 0x71`) BEFORE normal telemetry matching
            // so unsolicited 0x30 keepalive inquiries, 0xFF dashboard exits, and 0x00 empty ACKs are never dropped.
            if resp.sourceBoard == activeProfile.tftBoard && resp.command == 0x71 {
                handleTFTProjectionFrameOnQueue(resp)
                return
            }

            guard case .telemetryRead(let current) = inFlight else { return }
            // Match response to current in-flight serial request (board + register)
            guard resp.sourceBoard == current.spec.board && resp.register == current.spec.register else {
                return
            }

            cancelTimeoutTimer()
            inFlight = nil
            consecutiveTimeouts = 0

            let nowUptime = ProcessInfo.processInfo.systemUptime
            let hadPriorTireSamples = stateLock.withLock { _telemetry.tirePressure.hasSamples }
            var updatedTelemetry: VehicleBLETelemetry?
            let decodedOK = stateLock.withLock { () -> Bool in
                let ok = _telemetry.applyDecodedPayload(
                    resp.payload,
                    for: current.field,
                    voltageScale: current.voltageScale,
                    voltageSourceDesc: current.voltageLabel,
                    powerDecodingMode: activeProfile.powerDecodingMode,
                    uptime: nowUptime
                )
                if ok {
                    _successfulReads += 1
                    updatedTelemetry = _telemetry
                } else {
                    _failedReads += 1
                    if current.field != .voltage {
                        _telemetry.clearField(current.field)
                        updatedTelemetry = _telemetry
                    }
                }
                return ok
            }
            if decodedOK {
                perFieldFailCounts[current.field] = 0
                if current.field == .tirePressure {
                    // TPMS sensors report slowly; poll every 30s so 5-6 Hz speed/power stays uncontested.
                    perFieldCooldownUntil[.tirePressure] = nowUptime + 30.0
                    let hasNow = stateLock.withLock { _telemetry.tirePressure.hasSamples }
                    if hasNow && !hadPriorTireSamples {
                        emitLog("原厂胎压与胎温 (0x04:0x8A) 已收到有效回包")
                    }
                } else {
                    perFieldCooldownUntil.removeValue(forKey: current.field)
                }
                everSucceededFields.insert(current.field)
                if current.field == .voltage, let candIdx = current.voltageCandidateIndex {
                    if lockedVoltageCandidateIndex != candIdx {
                        lockedVoltageCandidateIndex = candIdx
                        let vStr = stateLock.withLock { _telemetry.packVoltageVolts }.map { String(format: "%.2fV", $0) } ?? "--"
                        emitLog("已锁定电池电压寄存器：\(current.voltageLabel ?? "") -> \(vStr)")
                    }
                } else if current.field == .speed {
                    lastSpeedSuccessUptime = nowUptime
                    if speedWindowStart == 0 {
                        speedWindowStart = nowUptime
                        speedWindowCount = 0
                    } else {
                        speedWindowCount += 1
                        let elapsed = nowUptime - speedWindowStart
                        if elapsed >= 1.5 {
                            let hz = Double(speedWindowCount) / elapsed
                            stateLock.withLock { _measuredSpeedHz = hz }
                            speedWindowStart = nowUptime
                            speedWindowCount = 0
                        }
                    }
                }
            } else if current.field == .voltage {
                advanceVoltageProbeCandidateOnQueue(reason: "返回值不在主电瓶区间 (25V..115V)")
            } else {
                let fails = (perFieldFailCounts[current.field] ?? 0) + 1
                perFieldFailCounts[current.field] = fails
                if current.field == .tirePressure || fails >= 2 {
                    let cd = current.field == .tirePressure ? (fails == 1 ? 60.0 : 300.0) : timing.registerCooldownSec
                    perFieldCooldownUntil[current.field] = nowUptime + cd
                }
                emitLog("寄存器 \(current.field.displayName) 返回无效值或长度不足（\(resp.payload.count)B），已降级显示 --")
            }
            if let snap = updatedTelemetry {
                onTelemetryUpdated?(snap)
            }
            scheduleNextPollOnQueue()
        } catch let err as NinebotV2CryptoError {
            consecutiveMACErrors += 1
            stateLock.withLock { _failedReads += 1 }
            emitLog("密文响应校验失败（第 \(consecutiveMACErrors) 次）：\(err.localizedDescription)")
            if consecutiveMACErrors >= timing.maxConsecutiveMACErrors {
                forceReconnectOnQueue(reason: "数据校验异常，请关闭官方「九号出行」后台")
            }
        } catch {
            consecutiveMACErrors += 1
            emitLog("密文响应解析异常（第 \(consecutiveMACErrors) 次）：\(error.localizedDescription)")
            if consecutiveMACErrors >= timing.maxConsecutiveMACErrors {
                forceReconnectOnQueue(reason: "数据校验异常")
            }
        }
    }

    // MARK: - Serial Dual-Rate Polling Scheduler (Max 1 In-Flight)

    private func scheduleNextPollOnQueue() {
        nextPollWorkItem?.cancel()
        guard userWantsConnection, session?.isAuthenticated == true else { return }
        let interval = externalControllerYieldMode ? max(timing.pollIntervalSec, 1.2) : timing.pollIntervalSec
        let item = DispatchWorkItem { [weak self] in
            self?.sendNextPollIfIdleOnQueue()
        }
        nextPollWorkItem = item
        queue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    private func sendNextPollIfIdleOnQueue() {
        guard userWantsConnection,
              let session,
              session.isAuthenticated,
              inFlight == nil,
              handshakePhase == .authenticated else { return }

        // Priority 1: Whitelisted TFT projection commands (`0x23:0x71`) execute strictly serialized
        // ahead of normal telemetry polling so `txCounter` stays monotonic with zero race.
        if !pendingProjectionCommands.isEmpty {
            let pending = pendingProjectionCommands.removeFirst()
            sendProjectionCommandOnQueue(pending, session: session)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard let nextField = selectNextField(now: now) else {
            // All fields currently cooling down -> retry shortly
            scheduleNextPollOnQueue()
            return
        }
        var spec = activeProfile.spec(for: nextField)
        var voltageScale = activeProfile.voltageScale
        var voltageLabel: String?
        var voltageCandIdx: Int?
        if nextField == .voltage {
            let candidates = activeProfile.voltageProbeCandidates
            if !candidates.isEmpty {
                let idx = min(lockedVoltageCandidateIndex ?? voltageProbeIndex, candidates.count - 1)
                let chosen = candidates[idx]
                spec = chosen.spec
                voltageScale = chosen.scale
                voltageLabel = chosen.label
                voltageCandIdx = idx
            }
        }

        do {
            let (wire, ctr) = try session.makeReadRegisterFrame(
                board: spec.board,
                register: spec.register,
                readLength: spec.length
            )
            inFlight = .telemetryRead(InFlightRequest(
                field: nextField,
                spec: spec,
                counter: ctr,
                sentAt: now,
                voltageScale: voltageScale,
                voltageLabel: voltageLabel,
                voltageCandidateIndex: voltageCandIdx
            ))
            transport.writeWithoutResponse(wire)
            scheduleTimeout(seconds: timing.requestTimeoutSec) { [weak self] in
                self?.handleRequestTimeoutOnQueue(expectedCounter: ctr)
            }
        } catch {
            emitLog("构造只读帧失败（\(nextField.displayName)）：\(error.localizedDescription)")
            forceReconnectOnQueue(reason: "蓝牙通信异常")
        }
    }

    // MARK: - Opt-in Whitelisted TFT Projection (`0x23:0x71`) Serial Handlers

    private func enqueueProjectionCommandOnQueue(
        _ command: NinebotTFTProjectionCommand,
        front: Bool,
        attempt: Int,
        maxAttempts: Int
    ) {
        switch command {
        case .start:
            pendingProjectionCommands.removeAll { item in
                if case .start = item.command { return true }
                if case .stop = item.command { return true }
                return false
            }
        case .stop:
            pendingProjectionCommands.removeAll { item in
                if case .start = item.command { return true }
                if case .stop = item.command { return true }
                return false
            }
        case .keepaliveReply:
            pendingProjectionCommands.removeAll { $0.command == .keepaliveReply }
        case .exitAck:
            pendingProjectionCommands.removeAll { $0.command == .exitAck }
        }
        let item = PendingProjectionCommand(command: command, attempt: attempt, maxAttempts: maxAttempts)
        if front {
            pendingProjectionCommands.insert(item, at: 0)
        } else {
            pendingProjectionCommands.append(item)
        }
        sendNextPollIfIdleOnQueue()
    }

    private func sendProjectionCommandOnQueue(
        _ pending: PendingProjectionCommand,
        session: NinebotReadOnlySessionProtocol
    ) {
        let tftBoard = activeProfile.tftBoard
        do {
            let (wire, ctr) = try session.makeTFTProjectionFrame(tftBoard: tftBoard, command: pending.command)
            let dataDesc = pending.command.payloadBytes.isEmpty
                ? "<空>"
                : pending.command.payloadBytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            emitLog(String(
                format: "TX TFT 0x71 %@：3E -> 0x%02X cmd=0x71 idx=0x%02X data=%@ (ctr=%u)",
                pending.command.logDescription, tftBoard, pending.command.indexByte, dataDesc, ctr
            ))

            if pending.command.expectsAck {
                let now = ProcessInfo.processInfo.systemUptime
                inFlight = .projectionCommand(InFlightProjectionCommand(
                    command: pending.command,
                    tftBoard: tftBoard,
                    counter: ctr,
                    attempt: pending.attempt,
                    maxAttempts: pending.maxAttempts,
                    sentAt: now
                ))
                switch pending.command {
                case .start(let mode):
                    activeProjectionMode = mode
                    stateLock.withLock {
                        _tftProjectionStats.startAttempts += 1
                        _tftProjectionStats.lastEventSummary = "已发开屏(\(mode.shortName) 第\(pending.attempt)/\(pending.maxAttempts)次)"
                    }
                    setTFTProjectionState(.starting(mode: mode, attempt: pending.attempt, maxAttempts: pending.maxAttempts))
                case .stop:
                    stateLock.withLock {
                        _tftProjectionStats.lastEventSummary = "已发优雅退屏(0x00)"
                    }
                    setTFTProjectionState(.stopping)
                case .keepaliveReply, .exitAck:
                    break
                }
                transport.writeWithoutResponse(wire)
                scheduleTimeout(seconds: timing.tftCommandTimeoutSec) { [weak self] in
                    self?.handleProjectionTimeoutOnQueue(expectedCounter: ctr)
                }
            } else {
                // Scooter does not send an ACK for our replies (`0x30` keepalive reply / `0xFF` exit ACK)
                transport.writeWithoutResponse(wire)
                switch pending.command {
                case .keepaliveReply:
                    activeSessionKeepaliveReplies += 1
                    stateLock.withLock {
                        _tftProjectionStats.keepaliveRepliesSent += 1
                        _tftProjectionStats.lastEventSummary = "已回 0x71/0x30 探活应答 [01]（累计 \(_tftProjectionStats.keepaliveRepliesSent) 次）"
                    }
                    if let mode = activeProjectionMode {
                        setTFTProjectionState(.active(mode: mode, keepaliveReplies: activeSessionKeepaliveReplies))
                    }
                case .exitAck:
                    stateLock.withLock {
                        _tftProjectionStats.exitAcksSent += 1
                        _tftProjectionStats.lastEventSummary = "已回 0x71/0xFF 空载荷退出 ACK"
                    }
                case .start, .stop:
                    break
                }
                scheduleNextPollOnQueue()
            }
        } catch {
            emitLog("发送 TFT 0x71 指令被拦截或失败：\(error.localizedDescription)")
            if case .start = pending.command {
                setTFTProjectionState(.noAckFallback(message: "自动开屏未生效，已继续普通投屏"))
            }
            scheduleNextPollOnQueue()
        }
    }

    private func handleTFTProjectionFrameOnQueue(_ resp: NinebotRegisterResponse) {
        let hexStr = formatHex(resp.payload)
        switch resp.register {
        case 0x00:
            emitLog(String(
                format: "RX TFT 0x71 ACK：0x%02X -> 3E cmd=0x71 idx=0x00 data=%@ (ctr=%u)",
                resp.sourceBoard, hexStr, resp.counter
            ))
            stateLock.withLock {
                _tftProjectionStats.acksReceived += 1
            }
            if case .projectionCommand(let proj) = inFlight, proj.command.indexByte == 0x00 {
                cancelTimeoutTimer()
                inFlight = nil
                consecutiveTimeouts = 0
                let rttMs = max(0, (ProcessInfo.processInfo.systemUptime - proj.sentAt) * 1000.0)
                switch proj.command {
                case .start(let mode):
                    tftRetryWorkItem?.cancel()
                    tftRetryWorkItem = nil
                    dashboardExitedProjection = false
                    activeProjectionMode = mode
                    activeSessionKeepaliveReplies = 0
                    stateLock.withLock {
                        _tftProjectionStats.lastEventSummary = String(format: "0x23 毫秒级开屏应答 (%.0fms · data=%@)", rttMs, hexStr)
                    }
                    setTFTProjectionState(.active(mode: mode, keepaliveReplies: 0))
                    emitLog(String(format: "✅ TFT 开屏成功（%@，%.0f ms 收到 0x23 加密应答 data=%@）", mode.shortName, rttMs, hexStr))
                case .stop:
                    tftRetryWorkItem?.cancel()
                    tftRetryWorkItem = nil
                    activeProjectionMode = nil
                    activeSessionKeepaliveReplies = 0
                    stateLock.withLock {
                        _tftProjectionStats.lastEventSummary = String(format: "0x23 优雅退屏应答 (%.0fms)", rttMs)
                    }
                    setTFTProjectionState(.idle)
                    emitLog(String(format: "✅ TFT 优雅退屏成功（%.0f ms 收到 0x23 加密应答 data=%@）", rttMs, hexStr))
                case .keepaliveReply, .exitAck:
                    break
                }
                scheduleNextPollOnQueue()
            } else if tftProjectionEnabled && !dashboardExitedProjection {
                // Late ACK arrived after retry timeout -> promote state cleanly without disturbing telemetry inFlight
                let curState = stateLock.withLock { _tftProjectionState }
                if case .noAckFallback = curState {
                    let mode = activeProjectionMode ?? tftProjectionDefaultMode
                    activeProjectionMode = mode
                    setTFTProjectionState(.active(mode: mode, keepaliveReplies: activeSessionKeepaliveReplies))
                    emitLog("✅ 收到延迟到达的 0x23:0x71 开屏应答，TFT 投屏状态已更新为激活")
                }
            }

        case 0x30:
            emitLog(String(
                format: "RX TFT 0x71 探活询问：0x%02X -> 3E cmd=0x71 idx=0x30 data=%@ (ctr=%u)",
                resp.sourceBoard, hexStr, resp.counter
            ))
            stateLock.withLock {
                _tftProjectionStats.keepaliveInquiriesReceived += 1
            }
            if tftProjectionEnabled && !dashboardExitedProjection {
                enqueueProjectionCommandOnQueue(.keepaliveReply, front: true, attempt: 1, maxAttempts: 1)
            }

        case 0xFF:
            emitLog(String(
                format: "RX TFT 0x71 车机退出通知：0x%02X -> 3E cmd=0x71 idx=0xFF data=%@ (ctr=%u)",
                resp.sourceBoard, hexStr, resp.counter
            ))
            stateLock.withLock {
                _tftProjectionStats.dashboardExitsReceived += 1
            }
            if resp.payload.isEmpty || resp.payload.first == 0x00 {
                tftRetryWorkItem?.cancel()
                tftRetryWorkItem = nil
                pendingProjectionCommands.removeAll { pending in
                    if case .start = pending.command { return true }
                    return false
                }
                if case .projectionCommand(let proj) = inFlight, case .start = proj.command {
                    cancelTimeoutTimer()
                    inFlight = nil
                }
                dashboardExitedProjection = true
                activeProjectionMode = nil
                activeSessionKeepaliveReplies = 0
                setTFTProjectionState(.dashboardExited)
                if tftProjectionEnabled {
                    enqueueProjectionCommandOnQueue(.exitAck, front: true, attempt: 1, maxAttempts: 1)
                }
                onTFTDashboardExited?()
            }

        default:
            emitLog(String(
                format: "RX TFT 0x71 通知：0x%02X -> 3E cmd=0x71 idx=0x%02X data=%@ (ctr=%u)",
                resp.sourceBoard, resp.register, hexStr, resp.counter
            ))
        }
    }

    private func handleProjectionTimeoutOnQueue(expectedCounter: UInt32) {
        guard case .projectionCommand(let proj) = inFlight, proj.counter == expectedCounter else { return }
        inFlight = nil
        // Never increment `consecutiveTimeouts` so an unresponsive/locked TFT board can never drop BLE telemetry.
        switch proj.command {
        case .start(let mode):
            if proj.attempt < proj.maxAttempts && tftProjectionEnabled && !dashboardExitedProjection {
                emitLog(String(
                    format: "⚠️ TFT 0x23:0x71 开屏应答超时（第 %d/%d 次），%.1fs 后重试（期间正常轮询车速/电量）",
                    proj.attempt, proj.maxAttempts, timing.tftRetryDelaySec
                ))
                tftRetryWorkItem?.cancel()
                let nextAttempt = proj.attempt + 1
                let retry = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.userWantsConnection,
                          self.session?.isAuthenticated == true,
                          self.tftProjectionEnabled,
                          !self.dashboardExitedProjection else { return }
                    self.enqueueProjectionCommandOnQueue(
                        .start(mode),
                        front: false,
                        attempt: nextAttempt,
                        maxAttempts: proj.maxAttempts
                    )
                }
                tftRetryWorkItem = retry
                queue.asyncAfter(deadline: .now() + timing.tftRetryDelaySec, execute: retry)
            } else {
                let uiMsg = "自动开屏暂无回应（可能未开机或车型不支持），已继续正常投屏"
                stateLock.withLock {
                    _tftProjectionStats.lastEventSummary = "开屏 \(proj.maxAttempts) 次无应答，已回退纯 UDP"
                }
                setTFTProjectionState(.noAckFallback(message: uiMsg))
                emitLog("⚠️ 0x23:0x71 无应答（可能锁车未开机或固件不支持，已继续纯 UDP 推流）")
            }
        case .stop:
            activeProjectionMode = nil
            activeSessionKeepaliveReplies = 0
            setTFTProjectionState(.idle)
            emitLog("⚠️ TFT 0x23:0x71 优雅退屏应答超时（仪表可能已退屏）")
        case .keepaliveReply, .exitAck:
            break
        }
        scheduleNextPollOnQueue()
    }

    private func resetTFTProjectionSessionOnQueue() {
        tftRetryWorkItem?.cancel()
        tftRetryWorkItem = nil
        pendingProjectionCommands.removeAll()
        dashboardExitedProjection = false
        activeProjectionMode = nil
        activeSessionKeepaliveReplies = 0
        if stateLock.withLock({ _tftProjectionState }) != .idle {
            setTFTProjectionState(.idle)
        }
    }

    private func setTFTProjectionState(_ newState: NinebotTFTProjectionState) {
        stateLock.withLock { _tftProjectionState = newState }
        onTFTProjectionStateChanged?(newState)
    }

    private func formatHex(_ data: Data) -> String {
        guard !data.isEmpty else { return "<空>" }
        return data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private func selectNextField(now: TimeInterval) -> NinebotTelemetryField? {
        func isReady(_ field: NinebotTelemetryField) -> Bool {
            let spec = activeProfile.spec(for: field)
            guard spec.enabled else { return false }
            if let until = perFieldCooldownUntil[field], now < until { return false }
            return true
        }

        if externalControllerYieldMode {
            // Yield BLE radio airtime to the external motor controller: skip high-frequency
            // speed/power reads and only cycle low-frequency vehicle metadata (battery, voltage,
            // range, DIS lock/power state, main power).
            for offset in 0..<lowFreqOrder.count {
                let idx = (lowFreqIndex + offset) % lowFreqOrder.count
                let candidate = lowFreqOrder[idx]
                if isReady(candidate) {
                    lowFreqIndex = (idx + 1) % lowFreqOrder.count
                    pollsSinceLastLowFreq = 0
                    return candidate
                }
            }
            return nil
        }

        // Anti-stall speed priority: if speed hasn't refreshed in >= 300 ms (e.g. right after
        // connecting or after any non-speed register timeout), ALWAYS read speed next so
        // unsupported/slow registers can never starve real-time speed back-to-back.
        if isReady(.speed) && (lastSpeedSuccessUptime == 0 || now - lastSpeedSuccessUptime >= 0.30) {
            highFreqStep = 1
            pollsSinceLastLowFreq += 1
            return .speed
        }

        // Interleave 1 low-frequency register after every 8 high-frequency reads to keep
        // 2.4 GHz Wi-Fi+BLE radio contention gentle while holding ~4–5 Hz speed/power updates.
        if pollsSinceLastLowFreq >= 8 {
            // Fast-track remaining voltage fallback probe candidates without starving speed/power
            if lockedVoltageCandidateIndex == nil && voltageProbeIndex > 0 && isReady(.voltage) {
                pollsSinceLastLowFreq = 0
                return .voltage
            }
            for offset in 0..<lowFreqOrder.count {
                let idx = (lowFreqIndex + offset) % lowFreqOrder.count
                let candidate = lowFreqOrder[idx]
                if isReady(candidate) {
                    lowFreqIndex = (idx + 1) % lowFreqOrder.count
                    pollsSinceLastLowFreq = 0
                    return candidate
                }
            }
        }

        // 2:1 speed:power ratio boosts live speed polling (~6.3 Hz vs ~4.6 Hz) without increasing total BLE radio traffic.
        let highOrder: [NinebotTelemetryField] = (highFreqStep % 3 != 2) ? [.speed, .power] : [.power, .speed]
        highFreqStep &+= 1
        pollsSinceLastLowFreq += 1
        for candidate in highOrder where isReady(candidate) {
            return candidate
        }

        // Fallback to any ready low-frequency field if both high-frequency fields are disabled/cooling
        for offset in 0..<lowFreqOrder.count {
            let idx = (lowFreqIndex + offset) % lowFreqOrder.count
            let candidate = lowFreqOrder[idx]
            if isReady(candidate) {
                lowFreqIndex = (idx + 1) % lowFreqOrder.count
                pollsSinceLastLowFreq = 0
                return candidate
            }
        }
        return nil
    }

    // MARK: - Timeout & Reconnect Handling

    private func handleAuthTimeoutOnQueue() {
        guard handshakePhase == .awaitingPreComm || handshakePhase == .awaitingAuth else { return }
        let stage = handshakePhase == .awaitingPreComm ? "0x5B 预通信" : "0x5D 认证"
        handshakePhase = .idle
        emitLog("V2 \(stage)应答超时（\(String(format: "%.1fs", timing.authTimeoutSec))），准备断连重连")
        forceReconnectOnQueue(reason: "认证超时")
    }

    private func handleRequestTimeoutOnQueue(expectedCounter: UInt32) {
        guard case .telemetryRead(let current) = inFlight, current.counter == expectedCounter else { return }
        inFlight = nil
        stateLock.withLock { _failedReads += 1 }

        // While auto-probing optional voltage registers (e.g. BMS 0x07/0x06/0x05 on bikes without BMS),
        // an unsupported board timeout should smoothly advance to the next candidate without tripping
        // global link-loss reconnect!
        if current.field == .voltage && lockedVoltageCandidateIndex == nil {
            let candidates = activeProfile.voltageProbeCandidates
            if voltageProbeIndex + 1 < candidates.count {
                advanceVoltageProbeCandidateOnQueue(reason: "无应答")
                scheduleNextPollOnQueue()
                return
            }
        }

        consecutiveTimeouts += 1

        let fieldFails = (perFieldFailCounts[current.field] ?? 0) + 1
        perFieldFailCounts[current.field] = fieldFails

        // Never put `.speed` on long cooldown once it has already worked on this vehicle:
        // transient timeouts under 2.4GHz Wi-Fi+BLE coexistence should retry immediately,
        // while truly dead links still reconnect via `consecutiveTimeouts >= maxConsecutiveTimeouts`.
        var degradedSnap: VehicleBLETelemetry?
        if current.field == .speed && everSucceededFields.contains(.speed) {
            if fieldFails == 2 {
                emitLog("实时车速寄存器偶发超时，保持高优先重试（不降级冷却）")
            }
        } else if current.field == .tirePressure || fieldFails >= 2 {
            let cooldown: TimeInterval
            if current.field == .tirePressure {
                cooldown = fieldFails == 1 ? max(60.0, timing.registerCooldownSec) : min(timing.maxRegisterCooldownSec, 300.0)
            } else {
                // Exponential cooldown backoff (e.g. 15s -> 30s -> 60s -> 120s -> 240s -> 300s)
                // so unsupported registers on a given model stop stalling the serial bus.
                let expPower = Double(min(fieldFails - 2, 5))
                cooldown = min(timing.maxRegisterCooldownSec, timing.registerCooldownSec * pow(2.0, expPower))
            }
            perFieldCooldownUntil[current.field] = ProcessInfo.processInfo.systemUptime + cooldown
            if current.field == .voltage {
                voltageProbeIndex = 0
                lockedVoltageCandidateIndex = nil
            }
            degradedSnap = stateLock.withLock {
                _telemetry.clearField(current.field)
                return _telemetry
            }
            emitLog("寄存器 \(current.field.displayName) (0x\(String(format: "%02X", current.spec.board)):0x\(String(format: "%02X", current.spec.register))) 连续超时，已降级为 -- 并冷却 \(Int(cooldown))s")
        }
        if let snap = degradedSnap {
            onTelemetryUpdated?(snap)
        }

        if consecutiveTimeouts >= timing.maxConsecutiveTimeouts {
            forceReconnectOnQueue(reason: "连续超时，请关闭官方「九号出行」后台")
        } else {
            scheduleNextPollOnQueue()
        }
    }

    private func advanceVoltageProbeCandidateOnQueue(reason: String) {
        let candidates = activeProfile.voltageProbeCandidates
        guard !candidates.isEmpty else { return }
        if lockedVoltageCandidateIndex != nil {
            lockedVoltageCandidateIndex = nil
        }
        let nextIdx = voltageProbeIndex + 1
        if nextIdx < candidates.count {
            let prevLabel = candidates[min(voltageProbeIndex, candidates.count - 1)].label
            voltageProbeIndex = nextIdx
            emitLog("电压探测：\(prevLabel) \(reason)，尝试候选 \(candidates[nextIdx].label)")
        } else {
            // All candidates exhausted -> cool down voltage field gracefully without stalling speed/power
            voltageProbeIndex = 0
            perFieldCooldownUntil[.voltage] = ProcessInfo.processInfo.systemUptime + timing.registerCooldownSec
            let cleared = stateLock.withLock { () -> VehicleBLETelemetry in
                _telemetry.clearField(.voltage)
                return _telemetry
            }
            onTelemetryUpdated?(cleared)
            emitLog("电池电压候选寄存器均未命中，冷却 \(Int(timing.registerCooldownSec))s 后重试")
        }
    }

    private func forceReconnectOnQueue(reason: String) {
        cancelTimers()
        framer.reset()
        session?.reset()
        inFlight = nil
        handshakePhase = .idle
        resetTFTProjectionSessionOnQueue()
        isReconnectingDisconnect = true
        lastSpeedSuccessUptime = 0
        speedWindowStart = 0
        speedWindowCount = 0
        let cleared = stateLock.withLock { () -> VehicleBLETelemetry in
            _telemetry.clearLiveReadings()
            _measuredSpeedHz = 0
            return _telemetry
        }
        onTelemetryUpdated?(cleared)
        transport.disconnect()
        guard userWantsConnection else {
            isReconnectingDisconnect = false
            return
        }
        scheduleReconnectOnQueue(reason: reason)
    }

    private func scheduleReconnectOnQueue(reason: String) {
        reconnectWorkItem?.cancel()
        reconnectAttempt += 1
        let delay = min(
            timing.reconnectMaxDelaySec,
            timing.reconnectBaseDelaySec * pow(2.0, Double(min(reconnectAttempt - 1, 4)))
        )
        setState(.reconnecting(attempt: reconnectAttempt, reason: reason))
        emitLog("BLE 断开（\(reason)），\(String(format: "%.1fs", delay)) 后自动重连（将重置 counter 并重新握手）")

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.userWantsConnection, let creds = self.activeCredentials else { return }
            self.isReconnectingDisconnect = false
            self.setState(.connecting)
            self.transport.connect(deviceID: creds.preferredPeripheralID, snHint: creds.sn)
        }
        reconnectWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleTimeout(seconds: TimeInterval, block: @escaping () -> Void) {
        timeoutWorkItem?.cancel()
        let item = DispatchWorkItem(block: block)
        timeoutWorkItem = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelTimeoutTimer() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
    }

    private func cancelTimers() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        nextPollWorkItem?.cancel()
        nextPollWorkItem = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        tftRetryWorkItem?.cancel()
        tftRetryWorkItem = nil
    }

    private func setState(_ newState: NinebotBLEConnectionState) {
        stateLock.withLock { _state = newState }
        onStateChanged?(newState)
    }

    private func emitLog(_ msg: String) {
        onLog?(msg)
    }
}
