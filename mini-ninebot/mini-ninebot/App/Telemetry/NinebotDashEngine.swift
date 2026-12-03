//
//  NinebotDashEngine.swift
//  mini-ninebot
//
//  把 NinebotDashCore 的只读 BLE 遥测客户端、仪表渲染器、KCP/H264 推流器
//  封装成「记录」页所需的单一状态源。
//
//  数据链路：
//    CoreBluetoothTransport (NUS 6E4000xx)
//      -> NinebotBLETelemetryClient (0x5B / 0x5D / cmd=0x01 只读轮询)
//        -> VehicleBLETelemetry
//          -> TelemetrySnapshot -> DashboardRenderer (主题渲染)
//            -> NinebotStreamer.submitFrame (0x23:0x71 TFT 投屏)
//            -> CGImage (本机预览)
//

import Foundation
import SwiftUI
import Combine
import CoreBluetooth
import CoreVideo
import AVFoundation

// MARK: - 投屏出口（仪表 / CarPlay 二选一）

enum NinebotCastOutput: String, CaseIterable, Identifiable {
    case off
    case instrument
    case carPlay

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .instrument: return "仪表投屏"
        case .carPlay: return "CarPlay"
        }
    }

    var detail: String {
        switch self {
        case .off: return "只在本机显示仪表"
        case .instrument: return "推流到车机屏幕"
        case .carPlay: return "在本机运行 CarPlay"
        }
    }

    var systemImage: String {
        switch self {
        case .off: return "iphone"
        case .instrument: return "rectangle.on.rectangle"
        case .carPlay: return "car.fill"
        }
    }
}

// MARK: - 引擎

@MainActor
final class NinebotDashEngine: ObservableObject {

    enum Keys {
        static let sn = "ninebot.dash.ble.sn"
        static let key = "ninebot.dash.ble.key"
        static let name = "ninebot.dash.ble.name"
        static let theme = "ninebot.dash.theme"
        static let screen = "ninebot.dash.screen"
        static let target = "ninebot.dash.target"
        static let cast = "ninebot.dash.cast"
        static let profile = "ninebot.dash.profile"
    }

    // MARK: 连接状态

    @Published private(set) var connectionState: NinebotBLEConnectionState = .disconnected
    @Published private(set) var adapterState: BLEAdapterState = .unknown
    @Published private(set) var telemetry = VehicleBLETelemetry()
    @Published private(set) var logs: [String] = []

    // MARK: 实时统计

    @Published private(set) var speedHistory: [Double] = []
    @Published private(set) var peakPowerWatts: Double = 0
    @Published private(set) var peakRegenWatts: Double = 0
    @Published private(set) var readStats: (ok: UInt64, fail: UInt64) = (0, 0)
    @Published private(set) var speedPollHz: Double = 0

    // MARK: 凭证

    @Published var sn: String { didSet { store(sn, Keys.sn) } }
    @Published var keyHex: String { didSet { store(keyHex, Keys.key) } }
    @Published var deviceName: String { didSet { store(deviceName, Keys.name) } }

    // MARK: 仪表 / 投屏

    @Published var theme: DashboardTheme { didSet { store(theme.rawValue, Keys.theme) } }
    @Published var screenModel: NinebotDashboardModel { didSet { store(screenModel.rawValue, Keys.screen) } }
    @Published var targetIP: String { didSet { store(targetIP, Keys.target) } }
    /// 车型档位：决定各数据所在的板号/寄存器，选错会导致车速恒为 0
    @Published var profilePreset: NinebotVehicleProfile.Preset {
        didSet {
            store(profilePreset.rawValue, Keys.profile)
            if connectionState.isConnected {
                client.updateProfile(resolvedProfile)
                appendLog("已切换车型档位：\(profilePreset.displayName)")
            }
        }
    }
    @Published private(set) var castOutput: NinebotCastOutput = .off
    @Published private(set) var previewImage: CGImage?
    @Published private(set) var projectionState: NinebotTFTProjectionState = .idle
    @Published private(set) var streamStats = NinebotStreamStats()
    @Published private(set) var isRendering = false

    // MARK: 私有

    private let transport: CoreBluetoothTransport
    private let client: NinebotBLETelemetryClient
    private let renderer = DashboardRenderer()
    private let streamer = NinebotStreamer()
    private var renderTimer: Timer?
    private var activeCredentials: NinebotBLECredentials?

    // MARK: 初始化

    init() {
        let defaults = UserDefaults.standard
        sn = defaults.string(forKey: Keys.sn) ?? ""
        keyHex = defaults.string(forKey: Keys.key) ?? ""
        deviceName = defaults.string(forKey: Keys.name) ?? ""
        theme = DashboardTheme(rawValue: defaults.string(forKey: Keys.theme) ?? "") ?? .cyberSport
        screenModel = NinebotDashboardModel(rawValue: defaults.string(forKey: Keys.screen) ?? "") ?? .fiveInch
        targetIP = defaults.string(forKey: Keys.target) ?? "192.168.1.1"
        profilePreset = NinebotVehicleProfile.Preset(
            rawValue: defaults.string(forKey: Keys.profile) ?? ""
        ) ?? .mainstreamTwoWheeler

        transport = CoreBluetoothTransport()
        client = NinebotBLETelemetryClient(transport: transport)

        wireCallbacks()
        startRenderLoop()
    }

    /// 实际下发给客户端的车型参数
    var resolvedProfile: NinebotVehicleProfile {
        switch profilePreset {
        case .scooterGT3Series: return .scooterGT3
        case .custom, .mainstreamTwoWheeler: return .defaultTwoWheeler
        }
    }

    private func store(_ value: String, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    // MARK: - 回调接线

    private func wireCallbacks() {
        transport.onAdapterStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.adapterState = state
                if state == .poweredOff {
                    self.appendLog("蓝牙已关闭，请打开系统蓝牙")
                }
            }
        }

        transport.onLog = { [weak self] line in
            Task { @MainActor [weak self] in self?.appendLog("BLE · \(line)") }
        }

        client.onStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectionState = state
                self.appendLog("连接 · \(state.statusText)")
                if case .connected = state {
                    self.refreshStats()
                }
            }
        }

        client.onTelemetryUpdated = { [weak self] updated in
            Task { @MainActor [weak self] in self?.apply(updated) }
        }

        client.onTFTProjectionStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.projectionState = state
                self.appendLog("投屏 · \(Self.describe(state))")
            }
        }

        client.onTFTDashboardExited = { [weak self] in
            Task { @MainActor [weak self] in
                self?.appendLog("投屏 · 车机端已退出投屏")
            }
        }

        client.onLog = { [weak self] line in
            Task { @MainActor [weak self] in self?.appendLog("遥测 · \(line)") }
        }

        streamer.onStats = { [weak self] stats in
            Task { @MainActor [weak self] in self?.streamStats = stats }
        }

        streamer.onLog = { [weak self] line in
            Task { @MainActor [weak self] in self?.appendLog("投屏 · \(line)") }
        }
    }

    private static func describe(_ state: NinebotTFTProjectionState) -> String {
        switch state {
        case .idle: return "空闲"
        case .starting(let mode, let attempt, let maxAttempts):
            return "正在开屏（\(mode.rawValue) 第 \(attempt)/\(maxAttempts) 次）"
        case .active(let mode, let replies):
            return "投屏中（\(mode.rawValue) · 保活 \(replies)）"
        case .stopping: return "正在停止"
        case .dashboardExited: return "车机端已退出"
        case .noAckFallback(let message): return message
        }
    }

    // MARK: - 遥测写入

    private func apply(_ updated: VehicleBLETelemetry) {
        telemetry = updated
        if let speed = updated.speedKmh {
            speedHistory.append(speed)
            if speedHistory.count > 60 {
                speedHistory.removeFirst(speedHistory.count - 60)
            }
        }
        if let watts = updated.powerWatts {
            if watts > peakPowerWatts { peakPowerWatts = watts }
            if watts < peakRegenWatts { peakRegenWatts = watts }
        }
        refreshStats()
    }

    private func refreshStats() {
        readStats = client.readStats
        speedPollHz = client.speedPollHz
    }

    // MARK: - 连接控制

    var isConfigured: Bool {
        currentCredentials?.isConfigured ?? false
    }

    private var currentCredentials: NinebotBLECredentials? {
        let trimmedKey = keyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !trimmedKey.isEmpty else {
            return nil
        }
        return NinebotBLECredentials(
            sn: sn,
            bleKeyHex: trimmedKey,
            protocolKind: .v2Auth,
            preferredDeviceName: deviceName.isEmpty ? nil : deviceName
        )
    }

    func connect() {
        guard let credentials = currentCredentials, credentials.isConfigured else {
            appendLog("凭证不完整：需要车辆 SN 与 16/32 字节密钥")
            return
        }
        guard adapterState == .poweredOn || adapterState == .unknown else {
            appendLog("蓝牙不可用（\(adapterState.rawValue)），无法连接")
            return
        }
        activeCredentials = credentials
        speedHistory.removeAll()
        peakPowerWatts = 0
        peakRegenWatts = 0
        client.configureTFTProjection(enabled: castOutput == .instrument, mode: .simpleNavi)
        appendLog("开始连接 \(credentials.sn)（密钥 \(credentials.maskedBLEKey)）")
        client.connect(credentials: credentials, profile: resolvedProfile)
    }

    func disconnect() {
        if castOutput != .off {
            setCastOutput(.off)
        }
        client.disconnect()
        connectionState = .disconnected
        appendLog("已断开连接")
    }

    /// 配对成功后由界面回填
    func applyPairedCredential(sn newSN: String, key newKey: String, name newName: String) {
        sn = newSN
        keyHex = newKey
        deviceName = newName
        appendLog("已导入配对凭证：\(newSN)")
    }

    // MARK: - 主题 / 投屏

    func setCastOutput(_ output: NinebotCastOutput) {
        guard output != castOutput else { return }

        // 换出口前先彻底停掉当前通路，避免两路同时占用车机
        streamer.stop()
        client.requestTFTProjectionStop()

        switch output {
        case .off:
            client.configureTFTProjection(enabled: false, mode: .simpleNavi)
        case .instrument:
            client.configureTFTProjection(enabled: true, mode: .simpleNavi)
            if connectionState.isConnected {
                streamer.start(
                    targetIP: targetIP.trimmingCharacters(in: .whitespacesAndNewlines),
                    model: screenModel,
                    fps: 15
                )
                client.requestTFTProjectionStart(mode: .simpleNavi)
            } else {
                appendLog("仪表投屏已就绪，连接车辆后自动开屏")
            }
        case .carPlay:
            // 与仪表投屏互斥：彻底关掉车机推流通道，CarPlay 只在本机运行
            client.configureTFTProjection(enabled: false, mode: .simpleNavi)
            appendLog("已切换到 CarPlay，仪表投屏通道已关闭")
        }

        castOutput = output
        store(output.rawValue, Keys.cast)
    }

    /// CarPlay 会话结束后回到关闭态（互斥保证不会同时占用两路输出）
    func endCarPlay() {
        if castOutput == .carPlay {
            setCastOutput(.off)
        }
    }

    // MARK: - 渲染循环

    private func startRenderLoop() {
        guard renderTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.renderTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        renderTimer = timer
    }

    private func renderTick() {
        guard connectionState.isConnected || !speedHistory.isEmpty else {
            if isRendering { isRendering = false }
            return
        }
        let snapshot = makeSnapshot()
        guard let buffer = renderer.renderPixelBuffer(
            snapshot: snapshot,
            theme: theme,
            screenProfile: screenModel.screenProfile
        ) else { return }

        if castOutput == .instrument {
            streamer.submitFrame(buffer)
        }

        previewImage = renderer.makeCGImage(from: buffer)
        isRendering = true
    }

    /// 由 BLE 遥测构造渲染快照（不使用 GPS）
    func makeSnapshot() -> TelemetrySnapshot {
        let source = telemetry
        var snapshot = TelemetrySnapshot()

        snapshot.speedKmh = source.speedKmh ?? 0
        snapshot.maxSpeedKmh = source.tripMaxSpeedKmh ?? (speedHistory.max() ?? 0)
        snapshot.avgSpeedKmh = source.tripAvgSpeedKmh ?? 0
        snapshot.tripDistanceKm = source.tripDistanceKm ?? 0
        snapshot.tripDurationSec = source.tripDurationSec ?? 0

        snapshot.telemetrySource = .vehicleBLE
        snapshot.vehiclePowerWatts = source.powerWatts
        snapshot.peakPowerWatts = max(peakPowerWatts, source.peakPowerWatts)
        snapshot.peakRegenWatts = min(peakRegenWatts, source.peakRegenWatts)
        snapshot.vehicleBatteryPercent = source.batteryPercent
        snapshot.vehicleBatteryVoltage = source.packVoltageVolts
        snapshot.vehicleRangeKm = source.remainingRangeKm ?? source.estimatedRangeKm
        snapshot.tirePressure = source.tirePressure
        snapshot.bleConnected = connectionState.isConnected
        snapshot.batteryLevel = -1
        snapshot.isCharging = false
        snapshot.speedHistory = speedHistory
        snapshot.timestamp = Date()
        snapshot.isSimulated = false
        snapshot.dashboardConnected = streamStats.isRunning
        snapshot.maxScaleKmh = 80
        snapshot.hasGPSFix = false
        snapshot.vehicleTripDistanceKm = source.tripDistanceKm
        snapshot.vehicleRunningTimeSec = source.tripDurationSec
        return snapshot
    }

    // MARK: - 日志

    private func appendLog(_ line: String) {
        let stamp = Self.formatter.string(from: Date())
        logs.append("[\(stamp)] \(line)")
        if logs.count > 240 {
            logs.removeFirst(logs.count - 240)
        }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - 展示辅助

    var statusLabel: String { connectionState.statusText }

    var isConnected: Bool { connectionState.isConnected }

    var speedText: String {
        guard let speed = telemetry.speedKmh else { return "--" }
        return String(format: "%.1f", speed)
    }

    var powerText: String {
        guard let watts = telemetry.powerWatts else { return "--" }
        if abs(watts) >= 1000 {
            return String(format: "%+.1f kW", watts / 1000)
        }
        return String(format: "%+.0f W", watts)
    }

    var batteryText: String {
        guard let percent = telemetry.batteryPercent else { return "--" }
        return "\(percent)%"
    }

    var voltageText: String {
        guard let volts = telemetry.packVoltageVolts else { return "--" }
        return String(format: "%.1f V", volts)
    }

    var rangeText: String {
        guard let km = telemetry.remainingRangeKm ?? telemetry.estimatedRangeKm else { return "--" }
        return String(format: "%.0f km", km)
    }

    var tripText: String {
        guard let km = telemetry.tripDistanceKm else { return "--" }
        return String(format: "%.1f km", km)
    }

    var adapterLabel: String {
        switch adapterState {
        case .unknown: return "蓝牙待定"
        case .poweredOn: return "蓝牙已就绪"
        case .poweredOff: return "蓝牙已关闭"
        case .unauthorized: return "蓝牙未授权"
        case .unsupported: return "设备不支持蓝牙"
        }
    }
}
