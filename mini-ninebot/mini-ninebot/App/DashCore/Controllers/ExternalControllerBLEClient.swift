// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Generic, controller-agnostic BLE telemetry client managing connection lifecycle,
/// silent-disconnect watchdog, exponential backoff reconnect, trip integration,
/// speed refresh rate measurement, and automatic read-only parameter writeback.
public final class ExternalControllerBLEClient {
    public struct TimingConfig: Sendable {
        public var staleFrameTimeoutSec: TimeInterval
        public var watchdogTickSec: TimeInterval
        public var reconnectBaseDelaySec: TimeInterval
        public var reconnectMaxDelaySec: TimeInterval

        public static let standard = TimingConfig(
            staleFrameTimeoutSec: 5.0,
            watchdogTickSec: 0.5,
            reconnectBaseDelaySec: 2.0,
            reconnectMaxDelaySec: 15.0
        )

        public init(
            staleFrameTimeoutSec: TimeInterval = 5.0,
            watchdogTickSec: TimeInterval = 0.5,
            reconnectBaseDelaySec: TimeInterval = 2.0,
            reconnectMaxDelaySec: TimeInterval = 15.0
        ) {
            self.staleFrameTimeoutSec = max(0.2, staleFrameTimeoutSec)
            self.watchdogTickSec = max(0.05, watchdogTickSec)
            self.reconnectBaseDelaySec = max(0.05, reconnectBaseDelaySec)
            self.reconnectMaxDelaySec = max(self.reconnectBaseDelaySec, reconnectMaxDelaySec)
        }
    }

    private let transport: ControllerBLETransport
    private let timing: TimingConfig
    private let uptimeProvider: () -> TimeInterval
    private let queue = DispatchQueue(label: "NinebotDash.controller.client", qos: .userInitiated)
    private let stateLock = NSLock()

    private var driver: ExternalControllerDriver = ExternalControllerRegistry.makeDriver(for: .fardriver)
    private var activeConfig: ExternalControllerConfig = .default

    private var userWantsConnection = false
    private var isReconnectingDisconnect = false
    private var reconnectAttempt = 0
    private var connectedAtUptime: TimeInterval = 0
    private var lastValidFrameUptime: TimeInterval?
    private var lastKeepaliveUptime: TimeInterval?
    private var lastTripSpeedUptime: TimeInterval = 0
    private var tripActiveDurationSec: TimeInterval = 0
    private var speedWindowStart: TimeInterval = 0
    private var speedWindowCount: Int = 0
    private var watchdogTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var lastEmittedAutoParams: ExternalControllerAutoParams?
    private var forceNextAutoParamSync = false

    private var _state: ExternalControllerConnectionState = .disconnected
    private var _telemetry = ExternalControllerTelemetry()
    private var _validFrames: UInt64 = 0
    private var _droppedBytes: UInt64 = 0
    private var _measuredSpeedHz: Double = 0

    public var onStateChanged: ((ExternalControllerConnectionState) -> Void)?
    public var onTelemetryUpdated: ((ExternalControllerTelemetry) -> Void)?
    public var onAutoParamsDetected: ((ExternalControllerAutoParams, Bool) -> Void)? // (params, forceOverwriteManual)
    public var onConnectedDeviceUpdated: ((String, String) -> Void)? // (deviceName, deviceID)
    public var onLog: ((String) -> Void)?

    public var state: ExternalControllerConnectionState {
        stateLock.withLock { _state }
    }

    public var telemetry: ExternalControllerTelemetry {
        stateLock.withLock { _telemetry }
    }

    public var frameStats: (valid: UInt64, dropped: UInt64) {
        stateLock.withLock { (_validFrames, _droppedBytes) }
    }

    public var speedPollHz: Double {
        stateLock.withLock { _measuredSpeedHz }
    }

    public init(
        transport: ControllerBLETransport,
        timing: TimingConfig = .standard,
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.transport = transport
        self.timing = timing
        self.uptimeProvider = uptimeProvider
        wireTransportCallbacks()
    }

    deinit {
        disconnect()
    }

    public func updateConfig(_ config: ExternalControllerConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            let normalized = config.normalized()
            let kindChanged = self.activeConfig.kind != normalized.kind
            self.activeConfig = normalized
            if kindChanged {
                self.driver = ExternalControllerRegistry.makeDriver(for: normalized.kind)
                self.lastEmittedAutoParams = nil
            }
            let updated = self.stateLock.withLock { () -> ExternalControllerTelemetry in
                self.driver.recomputeDerivedMetrics(into: &self._telemetry, config: normalized)
                return self._telemetry
            }
            self.onTelemetryUpdated?(updated)
        }
    }

    public func connect(config: ExternalControllerConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            let normalized = config.normalized()
            guard normalized.isDeviceConfigured else {
                self.setState(.error(message: "请先扫描并选择外接控制器"))
                return
            }

            self.cancelTimers()
            self.activeConfig = normalized
            self.driver = ExternalControllerRegistry.makeDriver(for: normalized.kind)
            self.driver.reset()
            self.userWantsConnection = true
            self.isReconnectingDisconnect = false
            self.reconnectAttempt = 0
            self.connectedAtUptime = 0
            self.lastValidFrameUptime = nil
            self.lastKeepaliveUptime = nil
            self.lastTripSpeedUptime = 0
            self.speedWindowStart = 0
            self.speedWindowCount = 0
            self.lastEmittedAutoParams = nil
            self.forceNextAutoParamSync = false

            let cleared = self.stateLock.withLock { () -> ExternalControllerTelemetry in
                self._telemetry.clearLiveReadings()
                self._telemetry.autoParams = ExternalControllerAutoParams()
                self._telemetry.detectedProtocolLabel = nil
                self._measuredSpeedHz = 0
                return self._telemetry
            }
            self.onTelemetryUpdated?(cleared)

            self.setState(.connecting)
            let label = normalized.deviceNameHint.isEmpty
                ? (normalized.preferredDeviceID ?? normalized.kind.displayName)
                : normalized.deviceNameHint
            self.emitLog("正在连接外接控制器（\(normalized.kind.displayName) · 目标=\(label)）")
            self.transport.connect(
                deviceID: normalized.preferredDeviceID,
                nameHint: normalized.deviceNameHint,
                profile: self.driver.bleProfile
            )
        }
    }

    public func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.userWantsConnection = false
            self.isReconnectingDisconnect = false
            self.cancelTimers()
            self.driver.reset()
            self.lastValidFrameUptime = nil
            self.lastKeepaliveUptime = nil
            self.lastTripSpeedUptime = 0
            self.speedWindowStart = 0
            self.speedWindowCount = 0
            let cleared = self.stateLock.withLock { () -> ExternalControllerTelemetry in
                self._telemetry.clearLiveReadings()
                self._measuredSpeedHz = 0
                return self._telemetry
            }
            self.onTelemetryUpdated?(cleared)
            self.transport.disconnect()
            self.setState(.disconnected)
            self.emitLog("已主动断开外接控制器连接")
        }
    }

    /// Forces immediate re-emission of currently read controller parameters (or latches next arrival)
    /// so user can tap "重新读取控制器参数" to overwrite any prior manual overrides.
    public func requestReSyncAutoParams() {
        queue.async { [weak self] in
            guard let self else { return }
            let currentParams = self.stateLock.withLock { self._telemetry.autoParams }
            if currentParams.hasAnyValue {
                self.lastEmittedAutoParams = currentParams
                self.forceNextAutoParamSync = false
                self.emitLog("已触发重新同步控制器参数：\(currentParams.userSummaryText)")
                self.onAutoParamsDetected?(currentParams, true)
            } else {
                self.forceNextAutoParamSync = true
                self.lastEmittedAutoParams = nil
                self.emitLog("正在等待控制器下一轮只读参数帧…")
            }
        }
    }

    public func resetTripAndPeaks() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastTripSpeedUptime = 0
            self.tripActiveDurationSec = 0
            let updated = self.stateLock.withLock { () -> ExternalControllerTelemetry in
                self._telemetry.resetTripAndPeaks()
                return self._telemetry
            }
            self.onTelemetryUpdated?(updated)
        }
    }

    public func syncBarrier() {
        queue.sync {}
    }

    // MARK: - Transport Wiring

    private func wireTransportCallbacks() {
        transport.onConnected = { [weak self] name, id in
            self?.queue.async { self?.handleConnectedOnQueue(deviceName: name, deviceID: id) }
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

    private func handleConnectedOnQueue(deviceName: String, deviceID: String) {
        guard userWantsConnection else { return }
        cancelTimers()
        driver.reset()
        isReconnectingDisconnect = false
        reconnectAttempt = 0
        let now = uptimeProvider()
        connectedAtUptime = now
        lastValidFrameUptime = nil
        lastKeepaliveUptime = nil
        lastTripSpeedUptime = 0
        speedWindowStart = 0
        speedWindowCount = 0

        let displayLabel = deviceName.isEmpty
            ? (activeConfig.deviceNameHint.isEmpty ? activeConfig.kind.displayName : activeConfig.deviceNameHint)
            : deviceName
        setState(.connected(deviceName: displayLabel))
        emitLog("外接控制器已建链（\(activeConfig.kind.displayName) · \(displayLabel)），等待实时只读数据流…")
        onConnectedDeviceUpdated?(displayLabel, deviceID)
        startWatchdogTimerOnQueue()
    }

    private func handleDisconnectedOnQueue(reason: String?) {
        if isReconnectingDisconnect {
            isReconnectingDisconnect = false
            return
        }
        cancelTimers()
        driver.reset()
        lastValidFrameUptime = nil
        lastKeepaliveUptime = nil
        lastTripSpeedUptime = 0
        speedWindowStart = 0
        speedWindowCount = 0

        let cleared = stateLock.withLock { () -> ExternalControllerTelemetry in
            _telemetry.clearLiveReadings()
            _measuredSpeedHz = 0
            return _telemetry
        }
        onTelemetryUpdated?(cleared)

        guard userWantsConnection else {
            if state != .disconnected {
                setState(.disconnected)
            }
            return
        }
        scheduleReconnectOnQueue(reason: reason ?? "连接中断")
    }

    private func handleNotificationOnQueue(_ chunk: Data) {
        guard userWantsConnection else { return }
        let nowUptime = uptimeProvider()
        let nowDate = Date()
        var decodedResult = ControllerDecodeResult()
        var snapshot: ExternalControllerTelemetry?
        var autoParamsToEmit: (ExternalControllerAutoParams, Bool)?

        stateLock.withLock {
            decodedResult = driver.ingestNotification(
                chunk,
                into: &_telemetry,
                config: activeConfig,
                now: nowDate,
                uptime: nowUptime
            )
            if decodedResult.validFrames > 0 {
                _validFrames &+= UInt64(decodedResult.validFrames)
            }
            if decodedResult.droppedBytes > 0 {
                _droppedBytes &+= UInt64(decodedResult.droppedBytes)
            }
            if decodedResult.speedUpdated, let spd = _telemetry.speedKmh {
                updateTripMetricsLocked(speedKmh: spd, uptime: nowUptime)
            }
            if decodedResult.telemetryUpdated {
                snapshot = _telemetry
            }
            if decodedResult.autoParamsUpdated && _telemetry.autoParams.hasAnyValue {
                let candidate = _telemetry.autoParams
                if forceNextAutoParamSync || candidate != lastEmittedAutoParams {
                    let force = forceNextAutoParamSync
                    forceNextAutoParamSync = false
                    lastEmittedAutoParams = candidate
                    autoParamsToEmit = (candidate, force)
                }
            }
        }

        if let diag = decodedResult.diagnosticMessage {
            emitLog(diag)
        }

        if decodedResult.validFrames > 0 {
            lastValidFrameUptime = nowUptime
        }

        if decodedResult.speedUpdated {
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

        if let snap = snapshot {
            onTelemetryUpdated?(snap)
        }
        if let (params, force) = autoParamsToEmit {
            emitLog("已从控制器自动读取参数：\(params.userSummaryText)")
            onAutoParamsDetected?(params, force)
        }
    }

    private func updateTripMetricsLocked(speedKmh: Double, uptime: TimeInterval) {
        if speedKmh > _telemetry.tripMaxSpeedKmh {
            _telemetry.tripMaxSpeedKmh = speedKmh
        }
        if lastTripSpeedUptime > 0 {
            let dt = min(max(uptime - lastTripSpeedUptime, 0.0), 2.0)
            if speedKmh >= 0.8 {
                _telemetry.tripDistanceKm += (speedKmh / 3600.0) * dt
                tripActiveDurationSec += dt
                _telemetry.tripDurationSec = tripActiveDurationSec
                if tripActiveDurationSec >= 1.0 {
                    _telemetry.tripAvgSpeedKmh = _telemetry.tripDistanceKm / (tripActiveDurationSec / 3600.0)
                }
            }
        }
        lastTripSpeedUptime = uptime
    }

    // MARK: - Watchdog & Reconnect

    private func startWatchdogTimerOnQueue() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let intervalMs = max(50, Int((timing.watchdogTickSec * 1000.0).rounded()))
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.handleWatchdogTickOnQueue()
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func handleWatchdogTickOnQueue() {
        guard userWantsConnection, state.isConnected else { return }
        let now = uptimeProvider()

        // 1. Optional strictly read-only keep-alive poll if driver wants one
        if let keepalive = driver.makeReadOnlyKeepaliveIfNeeded(
            uptime: now,
            connectedAtUptime: connectedAtUptime,
            lastValidFrameUptime: lastValidFrameUptime,
            lastKeepaliveUptime: lastKeepaliveUptime
        ) {
            lastKeepaliveUptime = now
            transport.writeWithoutResponse(keepalive)
        }

        // 2. Detect silent power-off / link drop
        let reference = lastValidFrameUptime ?? connectedAtUptime
        if reference > 0 && (now - reference) >= timing.staleFrameTimeoutSec {
            let msg = lastValidFrameUptime == nil ? "未收到控制器数据" : "控制器数据中断"
            emitLog("外接控制器超过 \(String(format: "%.1f", timing.staleFrameTimeoutSec))s 无有效帧，主动断开重连（\(msg)）")
            forceReconnectOnQueue(reason: msg)
        }
    }

    private func forceReconnectOnQueue(reason: String) {
        cancelTimers()
        isReconnectingDisconnect = true
        transport.disconnect()
        let cleared = stateLock.withLock { () -> ExternalControllerTelemetry in
            _telemetry.clearLiveReadings()
            _measuredSpeedHz = 0
            return _telemetry
        }
        onTelemetryUpdated?(cleared)
        scheduleReconnectOnQueue(reason: reason)
    }

    private func scheduleReconnectOnQueue(reason: String) {
        reconnectWorkItem?.cancel()
        guard userWantsConnection else { return }
        reconnectAttempt += 1
        let expFactor = pow(1.6, Double(min(reconnectAttempt - 1, 6)))
        let delay = min(timing.reconnectMaxDelaySec, timing.reconnectBaseDelaySec * expFactor)
        setState(.reconnecting(attempt: reconnectAttempt, reason: reason))
        emitLog(String(format: "外接控制器将在 %.1fs 后尝试第 %d 次自动重连（原因：%@）", delay, reconnectAttempt, reason))

        let item = DispatchWorkItem { [weak self] in
            guard let self, self.userWantsConnection else { return }
            self.isReconnectingDisconnect = false
            self.setState(.connecting)
            self.transport.connect(
                deviceID: self.activeConfig.preferredDeviceID,
                nameHint: self.activeConfig.deviceNameHint,
                profile: self.driver.bleProfile
            )
        }
        reconnectWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelTimers() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    private func setState(_ newState: ExternalControllerConnectionState) {
        let changed = stateLock.withLock { () -> Bool in
            guard _state != newState else { return false }
            _state = newState
            return true
        }
        if changed {
            onStateChanged?(newState)
        }
    }

    private func emitLog(_ message: String) {
        onLog?(message)
    }
}
