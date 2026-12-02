// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if os(iOS)
import CoreBluetooth
import Foundation

#if canImport(NinebotDashCore)
import NinebotDashCore
#endif

/// Pure Apple CoreBluetooth implementation of `BLETransport` targeting Ninebot's
/// Nordic UART Service (`6E400001-B5A3-F393-E0A9-E50E24DCCA9E`).
/// - Writes strictly via `.withoutResponse` to `...0002`, automatically chunking by ATT MTU.
/// - Subscribes to notifications on `...0003`.
final class CoreBluetoothTransport: NSObject, BLETransport, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let nusServiceUUID = CBUUID(string: NinebotNUSConstants.serviceUUID)
    private static let nusWriteUUID = CBUUID(string: NinebotNUSConstants.writeCharacteristicUUID)
    private static let nusNotifyUUID = CBUUID(string: NinebotNUSConstants.notifyCharacteristicUUID)

    private let queue = DispatchQueue(label: "NinebotDash.ble.cb", qos: .userInitiated)
    private let lock = NSLock()

    private var central: CBCentralManager!
    private var activePeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private var userScanning = false
    private var pendingConnectDeviceID: String?
    private var pendingConnectSNHint: String?
    private var notifiedReady = false
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var fallbackScanWhileConnecting = false
    private var savedUUIDFallbackWork: DispatchWorkItem?
    private var connectedReprobeTimer: DispatchSourceTimer?
    private var triedFallbackConnectedIDs: [UUID: TimeInterval] = [:]
    private var connectingViaFallbackCandidate: UUID?
    private var connectingStartUptime: TimeInterval = 0
    private var lastLoggedUnmatchedConnectedSig: String?
    private var _connectedPeripheralID: String?

    // Independent secondary peripheral slot for external motor controllers (FarDriver, Votol, etc.)
    // running simultaneously alongside Ninebot NUS and passive Xiaoha scanning.
    private var controllerPeripheral: CBPeripheral?
    private var controllerWriteCharacteristic: CBCharacteristic?
    private var controllerNotifyCharacteristic: CBCharacteristic?
    private var controllerProfile: ControllerBLEProfile?
    private var controllerUserScanning = false
    private var controllerPendingDeviceID: String?
    private var controllerPendingNameHint: String?
    private var controllerNotifiedReady = false
    private var controllerFallbackScanWhileConnecting = false
    private var controllerSavedUUIDFallbackWork: DispatchWorkItem?
    private var _connectedControllerPeripheralID: String?
    private var controllerAdapter: CoreBluetoothControllerChannelAdapter?

    // Independent tertiary peripheral slot for smart BLE BMS protection boards (JK / JBD / ANT / Daly / TianPower / Yanyang)
    // running simultaneously alongside Ninebot NUS, external motor controller, and passive Xiaoha scanning.
    private var bmsPeripheral: CBPeripheral?
    private var bmsWriteCharacteristic: CBCharacteristic?
    private var bmsNotifyCharacteristic: CBCharacteristic?
    private var bmsActiveServiceUUID: String?
    private var bmsProfile: BMSBLEProfile?
    private var bmsUserScanning = false
    private var bmsPendingDeviceID: String?
    private var bmsPendingNameHint: String?
    private var bmsNotifiedReady = false
    private var bmsFallbackScanWhileConnecting = false
    private var bmsSavedUUIDFallbackWork: DispatchWorkItem?
    private var _connectedBMSPeripheralID: String?
    private var bmsAdapter: CoreBluetoothBMSChannelAdapter?

    // Independent periodic Xiaoha lithium battery broadcast scanner (works with or without Ninebot BLE)
    private var xiaohaEnabled = false
    private var xiaohaIntervalSec: TimeInterval = 20.0
    private var xiaohaBoundPrefix: String?
    private var xiaohaBoundDeviceID: String?
    private var xiaohaWindowActive = false
    private var xiaohaPausedForBackground = false
    private var appInBackground = false
    private var xiaohaKnownServiceUUIDs: [CBUUID] = []
    private var xiaohaBestInWindow: XiaohaBatteryReading?
    private var lastPublishedXiaohaPrefix: String?
    private var lastPublishedXiaohaRssi: Int = Int.min
    private var lastPublishedXiaohaUptime: TimeInterval = 0
    private var windowPublishedCurrentPrefix = false
    private var loggedXiaohaAdvServices = false
    private var loggedXiaohaUUIDCaptured = false
    private var xiaohaCycleTimer: DispatchSourceTimer?
    private var xiaohaWindowStopWork: DispatchWorkItem?
    private var isScanActive = false
    private var isScanningWithDuplicates = false
    private var activeScanServiceUUIDs: [CBUUID]?
    private var _isXiaohaBackgroundScanRestricted = false

    private var _adapterState: BLEAdapterState = .unknown

    var adapterState: BLEAdapterState {
        lock.withLock { _adapterState }
    }

    /// True while app is backgrounded with active Xiaoha scanning and no advertised Service UUID
    /// has been observed yet (iOS CoreBluetooth suspends unfiltered background scans).
    var isXiaohaBackgroundScanRestricted: Bool {
        lock.withLock { _isXiaohaBackgroundScanRestricted }
    }

    var connectedPeripheralID: String? {
        lock.withLock { _connectedPeripheralID }
    }

    var connectedControllerPeripheralID: String? {
        lock.withLock { _connectedControllerPeripheralID }
    }

    var connectedBMSPeripheralID: String? {
        lock.withLock { _connectedBMSPeripheralID }
    }

    /// Independent BLE transport channel for external motor controllers (simultaneous with Ninebot NUS).
    var controllerChannel: ControllerBLETransport {
        if let existing = controllerAdapter {
            return existing
        }
        let created = CoreBluetoothControllerChannelAdapter(owner: self)
        controllerAdapter = created
        return created
    }

    /// Independent BLE transport channel for smart BMS protection boards (simultaneous with Ninebot NUS & controller).
    var bmsChannel: BMSBLETransport {
        if let existing = bmsAdapter {
            return existing
        }
        let created = CoreBluetoothBMSChannelAdapter(owner: self)
        bmsAdapter = created
        return created
    }

    var onAdapterStateChanged: ((BLEAdapterState) -> Void)?
    var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)?
    var onXiaohaReading: ((XiaohaBatteryReading) -> Void)?
    var onConnected: (() -> Void)?
    var onConnectedDeviceID: ((String) -> Void)?
    var onDisconnected: ((String?) -> Void)?
    var onNotification: ((Data) -> Void)?
    var onLog: ((String) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionShowPowerAlertKey: true
        ])
    }

    func startScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.userScanning = true
            self.emitConnectedNUSPeripheralsOnQueue()
            self.syncUnderlyingScanOnQueue()
        }
    }

    func stopScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.userScanning = false
            self.syncUnderlyingScanOnQueue()
        }
    }

    /// Configures periodic passive BLE scanning for Xiaoha lithium battery broadcasts (`HBB...SOCxxx`).
    /// Runs independently of whether Ninebot vehicle BLE is connected, using short 4s burst windows
    /// to avoid 2.4 GHz Wi-Fi streaming interference and battery drain.
    func configureXiaohaScan(
        enabled: Bool,
        intervalSec: TimeInterval,
        boundPrefix: String?,
        boundDeviceID: String?
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let newPrefix = boundPrefix?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let newDeviceID = boundDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bindingChanged = (self.xiaohaBoundPrefix != newPrefix) || (self.xiaohaBoundDeviceID != newDeviceID)

            self.xiaohaEnabled = enabled
            self.xiaohaIntervalSec = min(max(intervalSec, 15.0), 60.0)
            self.xiaohaBoundPrefix = newPrefix
            self.xiaohaBoundDeviceID = newDeviceID
            if !enabled || bindingChanged {
                self.lastPublishedXiaohaPrefix = nil
                self.lastPublishedXiaohaRssi = Int.min
                self.lastPublishedXiaohaUptime = 0
                self.windowPublishedCurrentPrefix = false
            }
            self.updateXiaohaBackgroundRestrictionFlagOnQueue()

            if enabled && !self.xiaohaPausedForBackground {
                self.rebuildXiaohaCycleTimerOnQueue(fireImmediately: true)
            } else {
                self.stopXiaohaCycleTimerOnQueue()
            }
        }
    }

    /// Updates app background state; pauses periodic Xiaoha scanning when backgrounded without streaming.
    func setAppBackgroundState(inBackground: Bool, pauseXiaoha: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let prevPaused = self.xiaohaPausedForBackground
            let bgChanged = self.appInBackground != inBackground
            self.appInBackground = inBackground
            self.xiaohaPausedForBackground = pauseXiaoha
            self.updateXiaohaBackgroundRestrictionFlagOnQueue()

            if pauseXiaoha {
                self.stopXiaohaCycleTimerOnQueue()
            } else if self.xiaohaEnabled && (prevPaused || self.xiaohaCycleTimer == nil) {
                self.rebuildXiaohaCycleTimerOnQueue(fireImmediately: true)
            } else if bgChanged {
                if !inBackground && self.xiaohaEnabled {
                    self.beginXiaohaWindowOnQueue()
                } else {
                    self.syncUnderlyingScanOnQueue()
                }
            } else if self.xiaohaWindowActive {
                self.syncUnderlyingScanOnQueue()
            }
        }
    }

    /// Immediately triggers a single Xiaoha scan burst (if enabled).
    func triggerXiaohaScanNow() {
        queue.async { [weak self] in
            guard let self, self.xiaohaEnabled, !self.xiaohaPausedForBackground else { return }
            self.beginXiaohaWindowOnQueue()
        }
    }

    func connect(deviceID: String?, snHint: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopConnectedReprobeTimerOnQueue()
            self.cancelSavedUUIDFallbackOnQueue()
            self.fallbackScanWhileConnecting = false
            self.lastLoggedUnmatchedConnectedSig = nil
            self.cleanupActivePeripheral(cancelConnection: true)
            let cleanedID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.pendingConnectDeviceID = (cleanedID?.isEmpty == false) ? cleanedID : nil
            let cleanedSN = snHint.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if self.pendingConnectSNHint != cleanedSN {
                self.triedFallbackConnectedIDs.removeAll()
            }
            self.pendingConnectSNHint = cleanedSN
            self.attemptPendingConnectOnQueue()
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingConnectDeviceID = nil
            self.pendingConnectSNHint = nil
            self.stopConnectedReprobeTimerOnQueue()
            self.cancelSavedUUIDFallbackOnQueue()
            self.fallbackScanWhileConnecting = false
            self.lastLoggedUnmatchedConnectedSig = nil
            self.cleanupActivePeripheral(cancelConnection: true)
            self.syncUnderlyingScanOnQueue()
        }
    }

    func writeWithoutResponse(_ data: Data) {
        queue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  let writeChar = self.writeCharacteristic,
                  peripheral.state == .connected else { return }

            // Automatically chunk by negotiated ATT MTU so multi-block V2 handshake/telemetry frames never truncate even on 20B fallback MTU
            let maxLen = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
            if data.count <= maxLen {
                peripheral.writeValue(data, for: writeChar, type: .withoutResponse)
                return
            }
            var offset = 0
            while offset < data.count {
                let end = min(offset + maxLen, data.count)
                let chunk = data.subdata(in: offset..<end)
                peripheral.writeValue(chunk, for: writeChar, type: .withoutResponse)
                offset = end
            }
        }
    }

    // MARK: - External Controller Independent Channel Methods

    fileprivate func controllerStartScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.controllerUserScanning = true
            self.emitConnectedControllerPeripheralsOnQueue()
            self.syncUnderlyingScanOnQueue()
        }
    }

    fileprivate func controllerStopScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.controllerUserScanning = false
            self.syncUnderlyingScanOnQueue()
        }
    }

    fileprivate func controllerConnect(deviceID: String?, nameHint: String, profile: ControllerBLEProfile) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelControllerSavedUUIDFallbackOnQueue()
            self.controllerFallbackScanWhileConnecting = false
            self.cleanupControllerPeripheral(cancelConnection: true)
            let cleanedID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.controllerPendingDeviceID = (cleanedID?.isEmpty == false) ? cleanedID : nil
            self.controllerPendingNameHint = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            self.controllerProfile = profile
            self.attemptPendingControllerConnectOnQueue()
        }
    }

    fileprivate func controllerDisconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.controllerPendingDeviceID = nil
            self.controllerPendingNameHint = nil
            self.controllerProfile = nil
            self.cancelControllerSavedUUIDFallbackOnQueue()
            self.controllerFallbackScanWhileConnecting = false
            self.cleanupControllerPeripheral(cancelConnection: true)
            self.syncUnderlyingScanOnQueue()
        }
    }

    fileprivate func controllerWriteWithoutResponse(_ data: Data) {
        queue.async { [weak self] in
            guard let self,
                  let peripheral = self.controllerPeripheral,
                  let writeChar = self.controllerWriteCharacteristic,
                  peripheral.state == .connected else { return }
            let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse)
                ? .withoutResponse
                : .withResponse
            let maxLen = max(20, peripheral.maximumWriteValueLength(for: writeType))
            var offset = 0
            while offset < data.count {
                let end = min(offset + maxLen, data.count)
                let chunk = (offset == 0 && end == data.count) ? data : data.subdata(in: offset..<end)
                peripheral.writeValue(chunk, for: writeChar, type: writeType)
                offset = end
            }
        }
    }

    // MARK: - Smart BMS Independent Channel Methods

    fileprivate func bmsStartScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.bmsUserScanning = true
            self.emitConnectedBMSPeripheralsOnQueue()
            self.syncUnderlyingScanOnQueue()
        }
    }

    fileprivate func bmsStopScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.bmsUserScanning = false
            self.syncUnderlyingScanOnQueue()
        }
    }

    fileprivate func bmsConnect(deviceID: String?, nameHint: String, profile: BMSBLEProfile) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelBMSSavedUUIDFallbackOnQueue()
            self.bmsFallbackScanWhileConnecting = false
            self.cleanupBMSPeripheral(cancelConnection: true)
            let cleanedID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.bmsPendingDeviceID = (cleanedID?.isEmpty == false) ? cleanedID : nil
            self.bmsPendingNameHint = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            self.bmsProfile = profile
            self.attemptPendingBMSConnectOnQueue()
        }
    }

    fileprivate func bmsDisconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.bmsPendingDeviceID = nil
            self.bmsPendingNameHint = nil
            self.bmsProfile = nil
            self.cancelBMSSavedUUIDFallbackOnQueue()
            self.bmsFallbackScanWhileConnecting = false
            self.cleanupBMSPeripheral(cancelConnection: true)
            self.syncUnderlyingScanOnQueue()
        }
    }

    fileprivate func bmsWrite(_ data: Data, preferWithResponse: Bool) {
        queue.async { [weak self] in
            guard let self,
                  let peripheral = self.bmsPeripheral,
                  let writeChar = self.bmsWriteCharacteristic,
                  peripheral.state == .connected else { return }
            let supportsWithResp = writeChar.properties.contains(.write)
            let supportsWithoutResp = writeChar.properties.contains(.writeWithoutResponse)
            let writeType: CBCharacteristicWriteType
            if preferWithResponse && supportsWithResp {
                writeType = .withResponse
            } else if !preferWithResponse && supportsWithoutResp {
                writeType = .withoutResponse
            } else if supportsWithoutResp {
                writeType = .withoutResponse
            } else {
                writeType = .withResponse
            }
            let maxLen = max(20, peripheral.maximumWriteValueLength(for: writeType))
            var offset = 0
            while offset < data.count {
                let end = min(offset + maxLen, data.count)
                let chunk = (offset == 0 && end == data.count) ? data : data.subdata(in: offset..<end)
                peripheral.writeValue(chunk, for: writeChar, type: writeType)
                offset = end
            }
        }
    }

    // MARK: - Internal Connection & Periodic Xiaoha Scan Flow

    private var needsScanForNinebotConnect: Bool {
        (activePeripheral == nil || fallbackScanWhileConnecting) && (pendingConnectSNHint?.isEmpty == false)
    }

    private var needsScanForControllerConnect: Bool {
        (controllerPeripheral == nil || controllerFallbackScanWhileConnecting)
            && (controllerPendingNameHint?.isEmpty == false || controllerPendingDeviceID != nil)
    }

    private var needsScanForBMSConnect: Bool {
        (bmsPeripheral == nil || bmsFallbackScanWhileConnecting)
            && (bmsPendingNameHint?.isEmpty == false || bmsPendingDeviceID != nil)
    }

    private func rebuildXiaohaCycleTimerOnQueue(fireImmediately: Bool) {
        xiaohaCycleTimer?.cancel()
        xiaohaCycleTimer = nil
        guard xiaohaEnabled, !xiaohaPausedForBackground else { return }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        let startDelay: DispatchTime = fireImmediately ? .now() : .now() + xiaohaIntervalSec
        timer.schedule(deadline: startDelay, repeating: xiaohaIntervalSec, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.beginXiaohaWindowOnQueue()
        }
        xiaohaCycleTimer = timer
        timer.resume()
    }

    private func stopXiaohaCycleTimerOnQueue() {
        xiaohaCycleTimer?.cancel()
        xiaohaCycleTimer = nil
        endXiaohaWindowOnQueue()
    }

    private func updateXiaohaBackgroundRestrictionFlagOnQueue() {
        let restricted = appInBackground && xiaohaEnabled && !xiaohaPausedForBackground && xiaohaKnownServiceUUIDs.isEmpty
        lock.withLock { _isXiaohaBackgroundScanRestricted = restricted }
    }

    private func publishXiaohaReadingOnQueue(_ reading: XiaohaBatteryReading) {
        lastPublishedXiaohaPrefix = reading.devicePrefix
        lastPublishedXiaohaRssi = reading.rssi
        lastPublishedXiaohaUptime = reading.observedUptime
        onXiaohaReading?(reading)
    }

    private func shouldAcceptUnboundXiaohaCandidate(_ candidate: XiaohaBatteryReading, now: TimeInterval) -> Bool {
        guard let currentPrefix = lastPublishedXiaohaPrefix else { return true }
        if candidate.devicePrefix == currentPrefix { return true }
        // Require strong nearby signal + either old battery absent >60s or clearly closer (+8 dB)
        guard candidate.rssi >= -72 else { return false }
        let oldMissingLongEnough = (now - lastPublishedXiaohaUptime) > 60.0
        let clearlyCloser = candidate.rssi >= (lastPublishedXiaohaRssi + 8)
        return oldMissingLongEnough || clearlyCloser
    }

    private func beginXiaohaWindowOnQueue() {
        guard xiaohaEnabled, !xiaohaPausedForBackground, central.state == .poweredOn else { return }
        xiaohaWindowStopWork?.cancel()
        xiaohaBestInWindow = nil
        windowPublishedCurrentPrefix = false
        xiaohaWindowActive = true
        // In iOS background, CoreBluetooth ignores AllowDuplicates; forcing a fresh scan restart
        // when scanning with explicit Service UUIDs clears peripheral dedup cache so updated SOC arrives.
        let forceRestart = appInBackground && !userScanning && !xiaohaKnownServiceUUIDs.isEmpty
        syncUnderlyingScanOnQueue(forceRestart: forceRestart)

        let stopWork = DispatchWorkItem { [weak self] in
            self?.endXiaohaWindowOnQueue()
        }
        xiaohaWindowStopWork = stopWork
        // 4.0s burst window (closes immediately on bound-device hit to minimize 2.4GHz Wi-Fi contention)
        queue.asyncAfter(deadline: .now() + 4.0, execute: stopWork)
    }

    private func endXiaohaWindowOnQueue() {
        xiaohaWindowStopWork?.cancel()
        xiaohaWindowStopWork = nil
        let wasActive = xiaohaWindowActive
        let bestCandidate = xiaohaBestInWindow
        let publishedCurrent = windowPublishedCurrentPrefix
        xiaohaWindowActive = false
        xiaohaBestInWindow = nil
        windowPublishedCurrentPrefix = false

        let hasExplicitBind = (xiaohaBoundPrefix?.isEmpty == false) || (xiaohaBoundDeviceID?.isEmpty == false)
        if wasActive && !hasExplicitBind && !publishedCurrent, let candidate = bestCandidate {
            let now = ProcessInfo.processInfo.systemUptime
            if shouldAcceptUnboundXiaohaCandidate(candidate, now: now) {
                publishXiaohaReadingOnQueue(candidate)
            }
        }
        syncUnderlyingScanOnQueue()
    }

    private func syncUnderlyingScanOnQueue(forceRestart: Bool = false) {
        guard central.state == .poweredOn else { return }
        let wantScan = userScanning || controllerUserScanning || bmsUserScanning
            || needsScanForNinebotConnect || needsScanForControllerConnect || needsScanForBMSConnect
            || xiaohaWindowActive
        if !wantScan {
            if central.isScanning || isScanActive {
                central.stopScan()
            }
            isScanActive = false
            isScanningWithDuplicates = false
            activeScanServiceUUIDs = nil
            return
        }

        // In iOS background, CoreBluetooth suspends unfiltered (`withServices: nil`) scans;
        // always pass explicit known Service UUIDs when available so an unrelated Ninebot connect
        // scan never collapses Xiaoha's background filter back to nil.
        let serviceFilter: [CBUUID]?
        if appInBackground && !userScanning && !controllerUserScanning && !bmsUserScanning {
            var bgUUIDs: [CBUUID] = []
            if xiaohaWindowActive {
                for u in xiaohaKnownServiceUUIDs where !bgUUIDs.contains(u) {
                    bgUUIDs.append(u)
                }
            }
            if needsScanForNinebotConnect && !bgUUIDs.contains(Self.nusServiceUUID) {
                bgUUIDs.append(Self.nusServiceUUID)
            }
            if needsScanForControllerConnect, let profile = controllerProfile {
                for raw in profile.preferredServiceUUIDs {
                    let u = CBUUID(string: raw)
                    if !bgUUIDs.contains(u) { bgUUIDs.append(u) }
                }
            }
            if needsScanForBMSConnect, let profile = bmsProfile {
                for raw in profile.allCandidateServiceUUIDs {
                    let u = CBUUID(string: raw)
                    if !bgUUIDs.contains(u) { bgUUIDs.append(u) }
                }
            }
            serviceFilter = bgUUIDs.isEmpty ? nil : bgUUIDs
        } else {
            serviceFilter = nil
        }

        let wantDuplicates = userScanning || controllerUserScanning || bmsUserScanning || xiaohaWindowActive
        if !forceRestart
            && central.isScanning
            && isScanActive
            && isScanningWithDuplicates == wantDuplicates
            && activeScanServiceUUIDs == serviceFilter {
            return
        }

        if central.isScanning || isScanActive {
            central.stopScan()
        }
        isScanActive = true
        isScanningWithDuplicates = wantDuplicates
        activeScanServiceUUIDs = serviceFilter
        central.scanForPeripherals(withServices: serviceFilter, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: wantDuplicates
        ])
    }

    private func isExactSNMatch(_ candidateName: String?, targetSN: String) -> Bool {
        let norm = (candidateName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return !norm.isEmpty && norm == targetSN
    }

    private func matchesSNHint(_ candidateName: String?, targetSN: String) -> Bool {
        let norm = (candidateName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !norm.isEmpty, !targetSN.isEmpty else { return false }
        if norm == targetSN { return true }
        if norm.contains(targetSN) { return true }
        if norm.count >= 10 && targetSN.hasPrefix(norm) { return true }
        return false
    }

    private func emitConnectedNUSPeripheralsOnQueue() {
        guard central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.nusServiceUUID])
        for peripheral in connected {
            discoveredPeripherals[peripheral.identifier] = peripheral
            let rawName = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let device = BLEDiscoveredDevice(
                id: peripheral.identifier.uuidString,
                name: rawName.isEmpty ? "Ninebot BLE (系统已连)" : rawName,
                rssi: 0,
                advertisesNUS: true,
                advertisedServiceUUIDs: [Self.nusServiceUUID.uuidString]
            )
            onDiscoveredDevice?(device)
        }
    }

    private func findConnectedNinebotPeripheralOnQueue(
        excludingID: UUID? = nil
    ) -> (peripheral: CBPeripheral, matchLabel: String, isUnnamedFallback: Bool)? {
        guard central.state == .poweredOn else { return nil }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.nusServiceUUID])
            .filter { $0.identifier != excludingID }
        guard !connected.isEmpty else { return nil }

        for p in connected {
            discoveredPeripherals[p.identifier] = p
        }

        // 1. Saved UUID already connected at iOS OS level
        if let idStr = pendingConnectDeviceID, let savedUUID = UUID(uuidString: idStr),
           let exactID = connected.first(where: { $0.identifier == savedUUID }) {
            let label = (exactID.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (exactID, label.isEmpty ? exactID.identifier.uuidString : label, false)
        }

        // 2. Exact SN match among OS-connected NUS peripherals
        if let snHint = pendingConnectSNHint, !snHint.isEmpty {
            if let exact = connected.first(where: { isExactSNMatch($0.name, targetSN: snHint) }) {
                return (exact, exact.name ?? snHint, false)
            }
            if let partial = connected.first(where: { matchesSNHint($0.name, targetSN: snHint) }) {
                return (partial, partial.name ?? snHint, false)
            }
        }

        // 3. Safe fallback when OS has an unnamed/aliased Ninebot NUS peripheral connected
        //    (e.g. iOS system bonding / 无感解锁 stops advertising and hides or renames GAP name).
        //    V2 0x5B/0x5D authentication strictly validates SN + BLE key; failed candidates cool down for 45s.
        let now = ProcessInfo.processInfo.systemUptime
        let eligible = connected.filter { p in
            if let failedAt = triedFallbackConnectedIDs[p.identifier], (now - failedAt) < 45.0 {
                return false
            }
            return true
        }
        if let single = eligible.first, connected.count == 1 {
            let rawName = (single.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label = rawName.isEmpty ? "匿名 NUS 设备 (\(single.identifier.uuidString.prefix(8)))" : rawName
            return (single, label, true)
        }
        if let ninebotLike = eligible.first(where: { p in
            let n = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return n.isEmpty || n.contains("NINEBOT") || n.contains("SEGWAY") || n.hasPrefix("NB")
        }) {
            let rawName = (ninebotLike.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label = rawName.isEmpty ? "匿名 NUS 设备 (\(ninebotLike.identifier.uuidString.prefix(8)))" : rawName
            return (ninebotLike, label, true)
        }

        let summary = connected.map { p -> String in
            let n = (p.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(n.isEmpty ? "<未命名>" : n)(\(p.identifier.uuidString.prefix(8)))"
        }.joined(separator: ", ")
        if lastLoggedUnmatchedConnectedSig != summary {
            lastLoggedUnmatchedConnectedSig = summary
            onLog?("系统已连 NUS 设备暂未命中目标 SN（\(summary)），继续扫描广播…")
        }
        return nil
    }

    private func startConnectedReprobeTimerOnQueue() {
        guard connectedReprobeTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3.0, repeating: 3.0, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.central.state == .poweredOn else { return }
            guard self.pendingConnectSNHint?.isEmpty == false else {
                self.stopConnectedReprobeTimerOnQueue()
                return
            }
            if let active = self.activePeripheral, active.state == .connected {
                self.stopConnectedReprobeTimerOnQueue()
                return
            }
            let excludeID = self.fallbackScanWhileConnecting ? self.activePeripheral?.identifier : nil
            if let match = self.findConnectedNinebotPeripheralOnQueue(excludingID: excludeID) {
                if self.activePeripheral != nil {
                    self.cleanupActivePeripheral(cancelConnection: true)
                }
                self.onLog?("发现系统已连接的九号蓝牙设备 \(match.matchLabel)（无需广播），直接复用链路建链…")
                self.initiatePeripheralConnection(
                    match.peripheral,
                    isSavedUUIDAttempt: false,
                    isUnnamedFallback: match.isUnnamedFallback
                )
            }
        }
        connectedReprobeTimer = timer
        timer.resume()
    }

    private func stopConnectedReprobeTimerOnQueue() {
        connectedReprobeTimer?.cancel()
        connectedReprobeTimer = nil
    }

    private func cancelSavedUUIDFallbackOnQueue() {
        savedUUIDFallbackWork?.cancel()
        savedUUIDFallbackWork = nil
    }

    private func scheduleSavedUUIDFallbackOnQueue(for expectedID: UUID) {
        cancelSavedUUIDFallbackOnQueue()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let active = self.activePeripheral,
                  active.identifier == expectedID,
                  active.state != .connected else { return }
            self.fallbackScanWhileConnecting = true
            self.onLog?("已记住的设备 UUID 暂未连上，同步检索系统已连设备与广播…")
            if let match = self.findConnectedNinebotPeripheralOnQueue(excludingID: expectedID) {
                self.cleanupActivePeripheral(cancelConnection: true)
                self.onLog?("发现系统已连接的九号蓝牙设备 \(match.matchLabel)（无需广播），切换直连…")
                self.initiatePeripheralConnection(
                    match.peripheral,
                    isSavedUUIDAttempt: false,
                    isUnnamedFallback: match.isUnnamedFallback
                )
                return
            }
            self.syncUnderlyingScanOnQueue()
            self.startConnectedReprobeTimerOnQueue()
        }
        savedUUIDFallbackWork = work
        queue.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func attemptPendingConnectOnQueue() {
        guard central.state == .poweredOn else {
            onLog?("蓝牙尚未就绪（状态：\(mapState(central.state).rawValue)），等待蓝牙开启…")
            return
        }

        // 1. Direct retrieve by saved peripheral UUID (fastest reconnect, works even when bike stops advertising)
        if let idStr = pendingConnectDeviceID,
           let uuid = UUID(uuidString: idStr),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            if known.state == .connected {
                onLog?("通过已记住的设备 UUID 复用系统已连九号蓝牙…")
            } else {
                onLog?("通过已记住的设备 UUID 直连九号蓝牙…")
            }
            initiatePeripheralConnection(known, isSavedUUIDAttempt: true, isUnnamedFallback: false)
            return
        }

        // 2. Query peripherals already connected at iOS OS level (e.g. 无感解锁 / 系统蓝牙配对 / 官方 App 占链后停止广播)
        if let match = findConnectedNinebotPeripheralOnQueue() {
            onLog?("发现系统已连接的九号蓝牙设备 \(match.matchLabel)（无需广播），直接复用链路建链…")
            initiatePeripheralConnection(
                match.peripheral,
                isSavedUUIDAttempt: false,
                isUnnamedFallback: match.isUnnamedFallback
            )
            return
        }

        // 3. Match cached peripheral by SN broadcast name
        if let snHint = pendingConnectSNHint, !snHint.isEmpty {
            if let match = discoveredPeripherals.values.first(where: { matchesSNHint($0.name, targetSN: snHint) }) {
                initiatePeripheralConnection(match, isSavedUUIDAttempt: false, isUnnamedFallback: false)
                return
            }
            // 4. Scan to discover peripheral matching SN + periodically re-probe OS-connected NUS devices
            onLog?("正在扫描广播名为 \(snHint) 的九号车辆…")
            syncUnderlyingScanOnQueue()
            startConnectedReprobeTimerOnQueue()
        }
    }

    private func initiatePeripheralConnection(
        _ peripheral: CBPeripheral,
        isSavedUUIDAttempt: Bool = false,
        isUnnamedFallback: Bool = false
    ) {
        cancelSavedUUIDFallbackOnQueue()
        fallbackScanWhileConnecting = false
        stopConnectedReprobeTimerOnQueue()
        activePeripheral = peripheral
        writeCharacteristic = nil
        notifyCharacteristic = nil
        notifiedReady = false
        connectingViaFallbackCandidate = isUnnamedFallback ? peripheral.identifier : nil
        connectingStartUptime = ProcessInfo.processInfo.systemUptime
        if isUnnamedFallback {
            triedFallbackConnectedIDs[peripheral.identifier] = connectingStartUptime
        }
        peripheral.delegate = self
        syncUnderlyingScanOnQueue()
        central.connect(peripheral, options: nil)
        if isSavedUUIDAttempt {
            scheduleSavedUUIDFallbackOnQueue(for: peripheral.identifier)
        }
    }

    private func cleanupActivePeripheral(cancelConnection: Bool) {
        cancelSavedUUIDFallbackOnQueue()
        fallbackScanWhileConnecting = false
        if let peripheral = activePeripheral {
            if cancelConnection && (peripheral.state == .connected || peripheral.state == .connecting) {
                central.cancelPeripheralConnection(peripheral)
            }
            peripheral.delegate = nil
        }
        activePeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        notifiedReady = false
        connectingViaFallbackCandidate = nil
        lock.withLock { _connectedPeripheralID = nil }
    }

    private func mapState(_ state: CBManagerState) -> BLEAdapterState {
        switch state {
        case .poweredOn: return .poweredOn
        case .poweredOff: return .poweredOff
        case .unauthorized: return .unauthorized
        case .unsupported: return .unsupported
        default: return .unknown
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let mapped = mapState(central.state)
        lock.withLock { _adapterState = mapped }
        onAdapterStateChanged?(mapped)

        if mapped == .poweredOn {
            if xiaohaEnabled && !xiaohaPausedForBackground {
                rebuildXiaohaCycleTimerOnQueue(fireImmediately: true)
            }
            if userScanning {
                emitConnectedNUSPeripheralsOnQueue()
                syncUnderlyingScanOnQueue()
            }
            if controllerUserScanning {
                emitConnectedControllerPeripheralsOnQueue()
                syncUnderlyingScanOnQueue()
            }
            if bmsUserScanning {
                emitConnectedBMSPeripheralsOnQueue()
                syncUnderlyingScanOnQueue()
            }
            if pendingConnectSNHint != nil && activePeripheral == nil {
                attemptPendingConnectOnQueue()
            }
            if (controllerPendingNameHint?.isEmpty == false || controllerPendingDeviceID != nil) && controllerPeripheral == nil {
                attemptPendingControllerConnectOnQueue()
            }
            if (bmsPendingNameHint?.isEmpty == false || bmsPendingDeviceID != nil) && bmsPeripheral == nil {
                attemptPendingBMSConnectOnQueue()
            }
        } else {
            stopConnectedReprobeTimerOnQueue()
            stopXiaohaCycleTimerOnQueue()
            cleanupActivePeripheral(cancelConnection: false)
            cleanupControllerPeripheral(cancelConnection: false)
            cleanupBMSPeripheral(cancelConnection: false)
            if mapped == .poweredOff {
                onDisconnected?("系统蓝牙已关闭")
                controllerAdapter?.onDisconnected?("系统蓝牙已关闭")
                bmsAdapter?.onDisconnected?("系统蓝牙已关闭")
            } else if mapped == .unauthorized {
                onDisconnected?("未授予蓝牙权限")
                controllerAdapter?.onDisconnected?("未授予蓝牙权限")
                bmsAdapter?.onDisconnected?("未授予蓝牙权限")
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gapName = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = !advName.isEmpty ? advName : gapName
        var serviceUUIDs: [CBUUID] = []
        var seenUUIDs = Set<CBUUID>()
        func addUUIDs(_ list: [CBUUID]) {
            for u in list where seenUUIDs.insert(u).inserted {
                serviceUUIDs.append(u)
            }
        }
        addUUIDs((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
        addUUIDs((advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? [])
        if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            addUUIDs(Array(serviceData.keys))
        }
        let serviceUUIDStrings = serviceUUIDs.map(\.uuidString)
        var manufacturerIDs: [UInt16] = []
        if let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, mfgData.count >= 2 {
            let mfgID = UInt16(mfgData[mfgData.startIndex]) | (UInt16(mfgData[mfgData.startIndex + 1]) << 8)
            manufacturerIDs.append(mfgID)
        }
        let hasNUS = serviceUUIDs.contains(Self.nusServiceUUID)
        let hasControllerService = serviceUUIDStrings.contains { raw in
            let upper = raw.uppercased()
            return ExternalControllerRegistry.allCandidateServiceUUIDs.contains { cand in
                cand == upper || (upper.count == 4 && cand.hasPrefix("0000\(upper)-"))
            }
        }
        let hasBMSService = serviceUUIDStrings.contains { raw in
            BMSDriverRegistry.allCandidateServiceUUIDs.contains { cand in
                BMSChecksum.uuidMatches(raw, expected: cand)
            }
        }
        let hasBMSMfg = manufacturerIDs.contains { AutoDetectBMSDriver.bleProfileStatic.manufacturerIDs.contains($0) }

        guard !trimmed.isEmpty || hasNUS || hasControllerService || hasBMSService || hasBMSMfg else { return }
        discoveredPeripherals[peripheral.identifier] = peripheral

        let device = BLEDiscoveredDevice(
            id: peripheral.identifier.uuidString,
            name: trimmed.isEmpty ? (hasNUS ? "Ninebot BLE" : (hasBMSService || hasBMSMfg ? "BMS 保护板" : "外接控制器")) : trimmed,
            rssi: RSSI.intValue,
            advertisesNUS: hasNUS,
            advertisedServiceUUIDs: serviceUUIDStrings,
            manufacturerIDs: manufacturerIDs
        )
        onDiscoveredDevice?(device)
        controllerAdapter?.onDiscoveredDevice?(device)
        bmsAdapter?.onDiscoveredDevice?(device)

        // Parse Xiaoha lithium battery broadcast (`HBB...SOCxxx`) whenever discovered
        if let xh = XiaohaAdvertisementParser.parse(
            name: trimmed,
            deviceID: peripheral.identifier.uuidString,
            rssi: RSSI.intValue,
            advertisedServiceUUIDs: serviceUUIDStrings
        ) {
            let hadKnownUUIDs = !xiaohaKnownServiceUUIDs.isEmpty
            for u in serviceUUIDs where !xiaohaKnownServiceUUIDs.contains(u) {
                xiaohaKnownServiceUUIDs.append(u)
            }
            if !xiaohaKnownServiceUUIDs.isEmpty {
                updateXiaohaBackgroundRestrictionFlagOnQueue()
                if !loggedXiaohaUUIDCaptured {
                    loggedXiaohaUUIDCaptured = true
                    loggedXiaohaAdvServices = true
                    let joined = xiaohaKnownServiceUUIDs.map(\.uuidString).joined(separator: ", ")
                    onLog?("小哈广播服务 UUID 已捕获：\(joined)（支持锁屏后台持续刷新）")
                }
                if !hadKnownUUIDs && appInBackground && xiaohaWindowActive {
                    syncUnderlyingScanOnQueue()
                }
            } else if !loggedXiaohaAdvServices {
                loggedXiaohaAdvServices = true
                onLog?("小哈广播未携带 Service UUID（锁屏期间 iOS 将暂停无过滤扫描，投屏时自动保持最近电量）")
            }

            if xiaohaEnabled && XiaohaAdvertisementParser.matchesBinding(
                xh,
                boundPrefix: xiaohaBoundPrefix,
                boundDeviceID: xiaohaBoundDeviceID
            ) {
                let hasExplicitBind = (xiaohaBoundPrefix?.isEmpty == false) || (xiaohaBoundDeviceID?.isEmpty == false)
                if hasExplicitBind {
                    publishXiaohaReadingOnQueue(xh)
                    if xiaohaWindowActive {
                        endXiaohaWindowOnQueue()
                    }
                } else if let curPrefix = lastPublishedXiaohaPrefix, xh.devicePrefix == curPrefix {
                    // Immediate refresh for the currently tracked battery; block weaker passing scooters
                    windowPublishedCurrentPrefix = true
                    publishXiaohaReadingOnQueue(xh)
                } else {
                    if xiaohaBestInWindow == nil || xh.rssi > (xiaohaBestInWindow?.rssi ?? Int.min) {
                        xiaohaBestInWindow = xh
                    }
                    if !xiaohaWindowActive && shouldAcceptUnboundXiaohaCandidate(xh, now: xh.observedUptime) {
                        publishXiaohaReadingOnQueue(xh)
                    }
                }
            }
        }

        let canSwitchFromStaleUUID = fallbackScanWhileConnecting
            && activePeripheral?.state != .connected
            && activePeripheral?.identifier != peripheral.identifier
        if (activePeripheral == nil || canSwitchFromStaleUUID),
           let targetSN = pendingConnectSNHint,
           !targetSN.isEmpty,
           peripheral.identifier != controllerPeripheral?.identifier,
           peripheral.identifier != bmsPeripheral?.identifier,
           (matchesSNHint(advName, targetSN: targetSN) || matchesSNHint(gapName, targetSN: targetSN)) {
            if canSwitchFromStaleUUID {
                cleanupActivePeripheral(cancelConnection: true)
            }
            onLog?("扫描命中目标车辆 \(trimmed)（RSSI=\(RSSI.intValue) dBm），正在建链…")
            initiatePeripheralConnection(peripheral, isSavedUUIDAttempt: false, isUnnamedFallback: false)
        }

        // Independent external controller scan matching (supports random MAC per power-up by matching name)
        let canSwitchControllerFromStaleUUID = controllerFallbackScanWhileConnecting
            && controllerPeripheral?.state != .connected
            && controllerPeripheral?.identifier != peripheral.identifier
        if (controllerPeripheral == nil || canSwitchControllerFromStaleUUID),
           peripheral.identifier != activePeripheral?.identifier,
           peripheral.identifier != bmsPeripheral?.identifier,
           let targetCtrlName = controllerPendingNameHint,
           !targetCtrlName.isEmpty,
           (matchesControllerNameHint(advName, target: targetCtrlName) || matchesControllerNameHint(gapName, target: targetCtrlName)) {
            if canSwitchControllerFromStaleUUID {
                cleanupControllerPeripheral(cancelConnection: true)
            }
            controllerAdapter?.onLog?("扫描命中目标控制器 \(trimmed)（RSSI=\(RSSI.intValue) dBm），正在建链…")
            initiateControllerPeripheralConnection(peripheral, isSavedUUIDAttempt: false)
        }

        // Independent Smart BMS scan matching
        let canSwitchBMSFromStaleUUID = bmsFallbackScanWhileConnecting
            && bmsPeripheral?.state != .connected
            && bmsPeripheral?.identifier != peripheral.identifier
        let bmsIDMatched = bmsPendingDeviceID.map { $0.caseInsensitiveCompare(peripheral.identifier.uuidString) == .orderedSame } ?? false
        let bmsNameMatched: Bool = {
            guard let targetBMSName = bmsPendingNameHint, !targetBMSName.isEmpty else { return false }
            return matchesControllerNameHint(advName, target: targetBMSName) || matchesControllerNameHint(gapName, target: targetBMSName)
        }()
        if (bmsPeripheral == nil || canSwitchBMSFromStaleUUID),
           bmsProfile != nil,
           peripheral.identifier != activePeripheral?.identifier,
           peripheral.identifier != controllerPeripheral?.identifier,
           (bmsIDMatched || bmsNameMatched) {
            if canSwitchBMSFromStaleUUID {
                cleanupBMSPeripheral(cancelConnection: true)
            }
            bmsAdapter?.onLog?("扫描命中目标 BMS \(trimmed)（RSSI=\(RSSI.intValue) dBm），正在建链…")
            initiateBMSPeripheralConnection(peripheral, isSavedUUIDAttempt: false)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if peripheral.identifier == activePeripheral?.identifier {
            cancelSavedUUIDFallbackOnQueue()
            fallbackScanWhileConnecting = false
            stopConnectedReprobeTimerOnQueue()
            syncUnderlyingScanOnQueue()
            let idStr = peripheral.identifier.uuidString
            lock.withLock { _connectedPeripheralID = idStr }
            onConnectedDeviceID?(idStr)
            onLog?("BLE 物理建链成功，正在发现 Nordic UART (NUS) 服务…")
            peripheral.discoverServices([Self.nusServiceUUID])
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier {
            cancelControllerSavedUUIDFallbackOnQueue()
            controllerFallbackScanWhileConnecting = false
            syncUnderlyingScanOnQueue()
            let idStr = peripheral.identifier.uuidString
            lock.withLock { _connectedControllerPeripheralID = idStr }
            controllerAdapter?.onLog?("控制器 BLE 物理建链成功，正在发现数据服务…")
            peripheral.discoverServices(nil)
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier {
            cancelBMSSavedUUIDFallbackOnQueue()
            bmsFallbackScanWhileConnecting = false
            syncUnderlyingScanOnQueue()
            let idStr = peripheral.identifier.uuidString
            lock.withLock { _connectedBMSPeripheralID = idStr }
            bmsAdapter?.onLog?("BMS 物理建链成功，正在发现数据服务…")
            peripheral.discoverServices(nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if peripheral.identifier == activePeripheral?.identifier {
            if connectingViaFallbackCandidate == peripheral.identifier {
                triedFallbackConnectedIDs[peripheral.identifier] = ProcessInfo.processInfo.systemUptime
            }
            cleanupActivePeripheral(cancelConnection: false)
            onDisconnected?("建链失败：\(error?.localizedDescription ?? "未知错误")")
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier {
            cleanupControllerPeripheral(cancelConnection: false)
            controllerAdapter?.onDisconnected?("建链失败：\(error?.localizedDescription ?? "未知错误")")
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier {
            cleanupBMSPeripheral(cancelConnection: false)
            bmsAdapter?.onDisconnected?("建链失败：\(error?.localizedDescription ?? "未知错误")")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if peripheral.identifier == activePeripheral?.identifier {
            let elapsed = ProcessInfo.processInfo.systemUptime - connectingStartUptime
            if connectingViaFallbackCandidate == peripheral.identifier && (!notifiedReady || elapsed < 8.0) {
                triedFallbackConnectedIDs[peripheral.identifier] = ProcessInfo.processInfo.systemUptime
            }
            cleanupActivePeripheral(cancelConnection: false)
            onDisconnected?(error?.localizedDescription ?? "车辆蓝牙已断开")
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier {
            cleanupControllerPeripheral(cancelConnection: false)
            controllerAdapter?.onDisconnected?(error?.localizedDescription ?? "控制器蓝牙已断开")
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier {
            cleanupBMSPeripheral(cancelConnection: false)
            bmsAdapter?.onDisconnected?(error?.localizedDescription ?? "BMS 蓝牙已断开")
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if peripheral.identifier == activePeripheral?.identifier {
            if let error {
                onLog?("发现 NUS 服务失败：\(error.localizedDescription)")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            guard let nus = peripheral.services?.first(where: { $0.uuid == Self.nusServiceUUID }) else {
                onLog?("该蓝牙设备不含 Ninebot NUS 服务 (6E400001)")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            peripheral.discoverCharacteristics([Self.nusWriteUUID, Self.nusNotifyUUID], for: nus)
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier {
            handleControllerDiscoveredServices(peripheral, error: error)
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier {
            handleBMSDiscoveredServices(peripheral, error: error)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if peripheral.identifier == activePeripheral?.identifier {
            if let error {
                onLog?("发现 NUS 特征失败：\(error.localizedDescription)")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            for char in service.characteristics ?? [] {
                if char.uuid == Self.nusWriteUUID {
                    writeCharacteristic = char
                } else if char.uuid == Self.nusNotifyUUID {
                    notifyCharacteristic = char
                    peripheral.setNotifyValue(true, for: char)
                }
            }
            if writeCharacteristic == nil || notifyCharacteristic == nil {
                onLog?("NUS 读写/通知特征不完整，断开重试")
                central.cancelPeripheralConnection(peripheral)
            }
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier {
            handleControllerDiscoveredCharacteristics(peripheral, service: service, error: error)
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier {
            handleBMSDiscoveredCharacteristics(peripheral, service: service, error: error)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if peripheral.identifier == activePeripheral?.identifier,
           characteristic.uuid == Self.nusNotifyUUID {
            if let error {
                onLog?("开启 NUS 通知失败：\(error.localizedDescription)")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            if characteristic.isNotifying && !notifiedReady {
                notifiedReady = true
                let mtu = peripheral.maximumWriteValueLength(for: .withoutResponse)
                onLog?("NUS 通知通道已开启（单次无回应最大写长 \(mtu)B）")
                onConnected?()
            }
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier,
           characteristic.uuid == controllerNotifyCharacteristic?.uuid {
            if let error {
                controllerAdapter?.onLog?("开启控制器通知通道失败：\(error.localizedDescription)")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            if characteristic.isNotifying && !controllerNotifiedReady {
                controllerNotifiedReady = true
                let name = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                controllerAdapter?.onLog?("控制器通知通道已开启（特征 \(characteristic.uuid.uuidString)）")
                controllerAdapter?.onConnected?(name, peripheral.identifier.uuidString)
            }
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier,
           characteristic.uuid == bmsNotifyCharacteristic?.uuid {
            if let error {
                bmsAdapter?.onLog?("开启 BMS 通知通道失败：\(error.localizedDescription)")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            if characteristic.isNotifying && !bmsNotifiedReady {
                bmsNotifiedReady = true
                let name = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let svcUUID = bmsActiveServiceUUID ?? characteristic.service?.uuid.uuidString
                bmsAdapter?.onLog?("BMS 通知通道已开启（特征 \(characteristic.uuid.uuidString)）")
                bmsAdapter?.onConnected?(name, peripheral.identifier.uuidString, svcUUID)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        if peripheral.identifier == activePeripheral?.identifier,
           characteristic.uuid == Self.nusNotifyUUID {
            onNotification?(data)
            return
        }
        if peripheral.identifier == controllerPeripheral?.identifier,
           characteristic.uuid == controllerNotifyCharacteristic?.uuid {
            controllerAdapter?.onNotification?(data)
            return
        }
        if peripheral.identifier == bmsPeripheral?.identifier,
           characteristic.uuid == bmsNotifyCharacteristic?.uuid {
            bmsAdapter?.onNotification?(data)
        }
    }

    // MARK: - External Controller Internal Helpers

    private func matchesControllerNameHint(_ candidateName: String?, target: String) -> Bool {
        let norm = (candidateName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let want = target.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !norm.isEmpty, !want.isEmpty else { return false }
        if norm == want { return true }
        if norm.contains(want) || want.contains(norm) { return true }
        return false
    }

    private func uuidMatches(_ cbUUID: CBUUID, expectedUUID: String) -> Bool {
        let actual = cbUUID.uuidString.uppercased()
        let want = expectedUUID.uppercased()
        if actual == want { return true }
        if actual.count == 4 && want == "0000\(actual)-0000-1000-8000-00805F9B34FB" { return true }
        if want.count == 4 && actual == "0000\(want)-0000-1000-8000-00805F9B34FB" { return true }
        return false
    }

    private func emitConnectedControllerPeripheralsOnQueue() {
        guard central.state == .poweredOn else { return }
        let cbuuids = ExternalControllerRegistry.allCandidateServiceUUIDs.map { CBUUID(string: $0) }
        guard !cbuuids.isEmpty else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: cbuuids)
        for peripheral in connected {
            discoveredPeripherals[peripheral.identifier] = peripheral
            let rawName = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let device = BLEDiscoveredDevice(
                id: peripheral.identifier.uuidString,
                name: rawName.isEmpty ? "外接控制器 (系统已连)" : rawName,
                rssi: 0,
                advertisesNUS: false,
                advertisedServiceUUIDs: ExternalControllerRegistry.allCandidateServiceUUIDs
            )
            controllerAdapter?.onDiscoveredDevice?(device)
        }
    }

    private func attemptPendingControllerConnectOnQueue() {
        guard central.state == .poweredOn else {
            controllerAdapter?.onLog?("蓝牙尚未就绪，等待开启后连接外接控制器…")
            return
        }
        guard let profile = controllerProfile else { return }

        // 1. Try saved peripheral UUID first (short 2.0s fallback for controllers with random MAC per boot)
        if let idStr = controllerPendingDeviceID,
           let uuid = UUID(uuidString: idStr),
           uuid != activePeripheral?.identifier,
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            controllerAdapter?.onLog?("正在尝试直连已记住的外接控制器 UUID…")
            initiateControllerPeripheralConnection(known, isSavedUUIDAttempt: true)
            return
        }

        // 2. Match cached peripheral by name
        if let nameHint = controllerPendingNameHint, !nameHint.isEmpty {
            if let match = discoveredPeripherals.values.first(where: {
                $0.identifier != activePeripheral?.identifier && matchesControllerNameHint($0.name, target: nameHint)
            }) {
                initiateControllerPeripheralConnection(match, isSavedUUIDAttempt: false)
                return
            }
            controllerAdapter?.onLog?("正在按名称「\(nameHint)」扫描附近外接控制器（\(profile.usesRandomAddressPerBoot ? "支持随机地址自动识别" : "标准扫描")）…")
            syncUnderlyingScanOnQueue()
        }
    }

    private func initiateControllerPeripheralConnection(_ peripheral: CBPeripheral, isSavedUUIDAttempt: Bool) {
        cancelControllerSavedUUIDFallbackOnQueue()
        controllerFallbackScanWhileConnecting = false
        controllerPeripheral = peripheral
        controllerWriteCharacteristic = nil
        controllerNotifyCharacteristic = nil
        controllerNotifiedReady = false
        peripheral.delegate = self
        syncUnderlyingScanOnQueue()
        central.connect(peripheral, options: nil)
        if isSavedUUIDAttempt {
            let delay: TimeInterval = (controllerProfile?.usesRandomAddressPerBoot == true) ? 2.0 : 4.0
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      let active = self.controllerPeripheral,
                      active.identifier == peripheral.identifier,
                      active.state != .connected else { return }
                self.controllerFallbackScanWhileConnecting = true
                self.controllerAdapter?.onLog?("已记住的控制器地址暂未响应，自动切换按名称扫描广播…")
                self.syncUnderlyingScanOnQueue()
            }
            controllerSavedUUIDFallbackWork = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func cancelControllerSavedUUIDFallbackOnQueue() {
        controllerSavedUUIDFallbackWork?.cancel()
        controllerSavedUUIDFallbackWork = nil
    }

    private func cleanupControllerPeripheral(cancelConnection: Bool) {
        cancelControllerSavedUUIDFallbackOnQueue()
        controllerFallbackScanWhileConnecting = false
        if let peripheral = controllerPeripheral {
            if cancelConnection && (peripheral.state == .connected || peripheral.state == .connecting) {
                central.cancelPeripheralConnection(peripheral)
            }
            peripheral.delegate = nil
        }
        controllerPeripheral = nil
        controllerWriteCharacteristic = nil
        controllerNotifyCharacteristic = nil
        controllerNotifiedReady = false
        lock.withLock { _connectedControllerPeripheralID = nil }
    }

    private func handleControllerDiscoveredServices(_ peripheral: CBPeripheral, error: Error?) {
        if let error {
            controllerAdapter?.onLog?("发现控制器服务失败：\(error.localizedDescription)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard let profile = controllerProfile, let services = peripheral.services, !services.isEmpty else {
            controllerAdapter?.onLog?("未发现任何蓝牙服务，断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }

        let orderedCandidates = profile.preferredServiceUUIDs + profile.fallbackServiceUUIDs
        var targetService: CBService?
        for cand in orderedCandidates {
            if let hit = services.first(where: { uuidMatches($0.uuid, expectedUUID: cand) }) {
                targetService = hit
                break
            }
        }
        if targetService == nil {
            let foundList = services.map { $0.uuid.uuidString }.joined(separator: ", ")
            controllerAdapter?.onLog?("未命中预期控制器服务（设备服务列表：\(foundList)），断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        if let svc = targetService {
            controllerAdapter?.onLog?("命中控制器服务 \(svc.uuid.uuidString)，正在发现特征值…")
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    private func handleControllerDiscoveredCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        if let error {
            controllerAdapter?.onLog?("发现控制器特征值失败：\(error.localizedDescription)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard let profile = controllerProfile, let chars = service.characteristics, !chars.isEmpty else {
            controllerAdapter?.onLog?("控制器服务下无可用特征值，断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }

        var chosenNotify: CBCharacteristic?
        for cand in profile.preferredNotifyUUIDs {
            if let hit = chars.first(where: {
                uuidMatches($0.uuid, expectedUUID: cand)
                    && ($0.properties.contains(.notify) || $0.properties.contains(.indicate))
            }) {
                chosenNotify = hit
                break
            }
        }
        if chosenNotify == nil && profile.allowAnyNotifyCharacteristicFallback {
            chosenNotify = chars.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) })
        }

        var chosenWrite: CBCharacteristic?
        for cand in profile.preferredWriteUUIDs {
            if let hit = chars.first(where: {
                uuidMatches($0.uuid, expectedUUID: cand)
                    && ($0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write))
            }) {
                chosenWrite = hit
                break
            }
        }
        if chosenWrite == nil, let n = chosenNotify,
           n.properties.contains(.writeWithoutResponse) || n.properties.contains(.write) {
            chosenWrite = n
        }

        guard let notifyChar = chosenNotify else {
            let charList = chars.map { $0.uuid.uuidString }.joined(separator: ", ")
            controllerAdapter?.onLog?("未找到支持通知的控制器特征值（现有特征：\(charList)），断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        controllerNotifyCharacteristic = notifyChar
        controllerWriteCharacteristic = chosenWrite
        peripheral.setNotifyValue(true, for: notifyChar)
    }

    // MARK: - Smart BMS Internal Helpers

    private func emitConnectedBMSPeripheralsOnQueue() {
        guard central.state == .poweredOn else { return }
        let cbuuids = BMSDriverRegistry.allCandidateServiceUUIDs.map { CBUUID(string: $0) }
        guard !cbuuids.isEmpty else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: cbuuids)
        for peripheral in connected {
            guard peripheral.identifier != activePeripheral?.identifier,
                  peripheral.identifier != controllerPeripheral?.identifier else { continue }
            discoveredPeripherals[peripheral.identifier] = peripheral
            let rawName = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let device = BLEDiscoveredDevice(
                id: peripheral.identifier.uuidString,
                name: rawName.isEmpty ? "BMS 保护板 (系统已连)" : rawName,
                rssi: 0,
                advertisesNUS: false,
                advertisedServiceUUIDs: BMSDriverRegistry.allCandidateServiceUUIDs
            )
            bmsAdapter?.onDiscoveredDevice?(device)
        }
    }

    private func attemptPendingBMSConnectOnQueue() {
        guard central.state == .poweredOn else {
            bmsAdapter?.onLog?("蓝牙尚未就绪，等待开启后连接 BMS 保护板…")
            return
        }
        guard bmsProfile != nil else { return }

        // 1. Direct retrieve by saved peripheral UUID
        if let idStr = bmsPendingDeviceID,
           let uuid = UUID(uuidString: idStr),
           uuid != activePeripheral?.identifier,
           uuid != controllerPeripheral?.identifier,
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            bmsAdapter?.onLog?("正在尝试直连已记住的 BMS 设备 UUID…")
            initiateBMSPeripheralConnection(known, isSavedUUIDAttempt: true)
            return
        }

        // 2. Match cached peripheral by name
        if let nameHint = bmsPendingNameHint, !nameHint.isEmpty {
            if let match = discoveredPeripherals.values.first(where: {
                $0.identifier != activePeripheral?.identifier
                    && $0.identifier != controllerPeripheral?.identifier
                    && matchesControllerNameHint($0.name, target: nameHint)
            }) {
                initiateBMSPeripheralConnection(match, isSavedUUIDAttempt: false)
                return
            }
            bmsAdapter?.onLog?("正在按名称「\(nameHint)」扫描附近 BMS 保护板…")
            syncUnderlyingScanOnQueue()
        } else if bmsPendingDeviceID != nil {
            bmsAdapter?.onLog?("正在扫描已绑定的 BMS 保护板…")
            syncUnderlyingScanOnQueue()
        }
    }

    private func initiateBMSPeripheralConnection(_ peripheral: CBPeripheral, isSavedUUIDAttempt: Bool) {
        cancelBMSSavedUUIDFallbackOnQueue()
        bmsFallbackScanWhileConnecting = false
        bmsPeripheral = peripheral
        bmsWriteCharacteristic = nil
        bmsNotifyCharacteristic = nil
        bmsActiveServiceUUID = nil
        bmsNotifiedReady = false
        peripheral.delegate = self
        syncUnderlyingScanOnQueue()
        central.connect(peripheral, options: nil)
        if isSavedUUIDAttempt {
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      let active = self.bmsPeripheral,
                      active.identifier == peripheral.identifier,
                      active.state != .connected else { return }
                self.bmsFallbackScanWhileConnecting = true
                self.bmsAdapter?.onLog?("已记住的 BMS 设备地址暂未响应，自动切换按名称扫描广播…")
                self.syncUnderlyingScanOnQueue()
            }
            bmsSavedUUIDFallbackWork = work
            queue.asyncAfter(deadline: .now() + 3.0, execute: work)
        }
    }

    private func cancelBMSSavedUUIDFallbackOnQueue() {
        bmsSavedUUIDFallbackWork?.cancel()
        bmsSavedUUIDFallbackWork = nil
    }

    private func cleanupBMSPeripheral(cancelConnection: Bool) {
        cancelBMSSavedUUIDFallbackOnQueue()
        bmsFallbackScanWhileConnecting = false
        if let peripheral = bmsPeripheral {
            if cancelConnection && (peripheral.state == .connected || peripheral.state == .connecting) {
                central.cancelPeripheralConnection(peripheral)
            }
            peripheral.delegate = nil
        }
        bmsPeripheral = nil
        bmsWriteCharacteristic = nil
        bmsNotifyCharacteristic = nil
        bmsActiveServiceUUID = nil
        bmsNotifiedReady = false
        lock.withLock { _connectedBMSPeripheralID = nil }
    }

    private func handleBMSDiscoveredServices(_ peripheral: CBPeripheral, error: Error?) {
        if let error {
            bmsAdapter?.onLog?("发现 BMS 服务失败：\(error.localizedDescription)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard let profile = bmsProfile, let services = peripheral.services, !services.isEmpty else {
            bmsAdapter?.onLog?("未发现任何 BMS 蓝牙服务，断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }

        let orderedCandidates = profile.preferredServiceUUIDs + profile.fallbackServiceUUIDs
        var targetService: CBService?
        for cand in orderedCandidates {
            if let hit = services.first(where: { uuidMatches($0.uuid, expectedUUID: cand) }) {
                targetService = hit
                break
            }
        }
        if targetService == nil {
            let foundList = services.map { $0.uuid.uuidString }.joined(separator: ", ")
            bmsAdapter?.onLog?("未命中预期 BMS 服务（设备服务列表：\(foundList)），断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        if let svc = targetService {
            bmsActiveServiceUUID = svc.uuid.uuidString
            bmsAdapter?.onLog?("命中 BMS 服务 \(svc.uuid.uuidString)，正在发现特征值…")
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    private func handleBMSDiscoveredCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        if let error {
            bmsAdapter?.onLog?("发现 BMS 特征值失败：\(error.localizedDescription)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard let profile = bmsProfile, let chars = service.characteristics, !chars.isEmpty else {
            bmsAdapter?.onLog?("BMS 服务下无可用特征值，断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }

        // Handle dual-FFE1 boards (e.g. JK BMS exposing two FFE1 characteristics: one notify, one write)
        var chosenNotify: CBCharacteristic?
        for cand in profile.preferredNotifyUUIDs {
            if let hit = chars.first(where: {
                uuidMatches($0.uuid, expectedUUID: cand)
                    && ($0.properties.contains(.notify) || $0.properties.contains(.indicate))
            }) {
                chosenNotify = hit
                break
            }
        }
        if chosenNotify == nil && profile.allowAnyNotifyCharacteristicFallback {
            chosenNotify = chars.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) })
        }

        var chosenWrite: CBCharacteristic?
        for cand in profile.preferredWriteUUIDs {
            if let hit = chars.first(where: {
                uuidMatches($0.uuid, expectedUUID: cand)
                    && ($0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write))
            }) {
                chosenWrite = hit
                break
            }
        }
        if chosenWrite == nil, let n = chosenNotify,
           n.properties.contains(.writeWithoutResponse) || n.properties.contains(.write) {
            chosenWrite = n
        }
        if chosenWrite == nil {
            chosenWrite = chars.first(where: { $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write) })
        }

        guard let notifyChar = chosenNotify else {
            let charList = chars.map { $0.uuid.uuidString }.joined(separator: ", ")
            bmsAdapter?.onLog?("未找到支持通知的 BMS 特征值（现有特征：\(charList)），断开重试")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        bmsNotifyCharacteristic = notifyChar
        bmsWriteCharacteristic = chosenWrite
        peripheral.setNotifyValue(true, for: notifyChar)
    }
}

/// Lightweight proxy exposing the secondary controller slot of `CoreBluetoothTransport`
/// as an independent `ControllerBLETransport`.
private final class CoreBluetoothControllerChannelAdapter: ControllerBLETransport {
    weak var owner: CoreBluetoothTransport?

    var adapterState: BLEAdapterState { owner?.adapterState ?? .unknown }
    var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)?
    var onConnected: ((String, String) -> Void)?
    var onDisconnected: ((String?) -> Void)?
    var onNotification: ((Data) -> Void)?
    var onLog: ((String) -> Void)?

    init(owner: CoreBluetoothTransport) {
        self.owner = owner
    }

    func startScan() { owner?.controllerStartScan() }
    func stopScan() { owner?.controllerStopScan() }
    func connect(deviceID: String?, nameHint: String, profile: ControllerBLEProfile) {
        owner?.controllerConnect(deviceID: deviceID, nameHint: nameHint, profile: profile)
    }
    func disconnect() { owner?.controllerDisconnect() }
    func writeWithoutResponse(_ data: Data) { owner?.controllerWriteWithoutResponse(data) }
}

/// Lightweight proxy exposing the tertiary Smart BMS slot of `CoreBluetoothTransport`
/// as an independent `BMSBLETransport`.
private final class CoreBluetoothBMSChannelAdapter: BMSBLETransport {
    weak var owner: CoreBluetoothTransport?

    var adapterState: BLEAdapterState { owner?.adapterState ?? .unknown }
    var onDiscoveredDevice: ((BLEDiscoveredDevice) -> Void)?
    var onConnected: ((String, String, String?) -> Void)?
    var onDisconnected: ((String?) -> Void)?
    var onNotification: ((Data) -> Void)?
    var onLog: ((String) -> Void)?

    init(owner: CoreBluetoothTransport) {
        self.owner = owner
    }

    func startScan() { owner?.bmsStartScan() }
    func stopScan() { owner?.bmsStopScan() }
    func connect(deviceID: String?, nameHint: String, profile: BMSBLEProfile) {
        owner?.bmsConnect(deviceID: deviceID, nameHint: nameHint, profile: profile)
    }
    func disconnect() { owner?.bmsDisconnect() }
    func write(_ data: Data, preferWithResponse: Bool) {
        owner?.bmsWrite(data, preferWithResponse: preferWithResponse)
    }
}
#endif
