import Foundation
import CoreBluetooth
import Combine
#if canImport(UIKit)
import UIKit
#endif

enum SessionError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

enum Phase: String {
    case idle, connecting, discovering, preparing, needsPairing, pairing, authenticating, done, failed
}

/// 会话层：移植自 NinebotDashX 的 NinebotVehicleConnection（仅保留认证/配对子集，
/// 去掉仪表导航、ANT BMS、投屏）。协议栈本身是 DashX 原文件，未做任何改动：
///   VehicleBLEFrame / V2Crypto / Advertisement / VehicleNavigationPolicy / NinebotVehicleKeyStore
final class NinebotSession: NSObject, ObservableObject {
    static let serviceID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let writeID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let notifyID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    struct Outgoing {
        var data: Data
        var offset: Int
    }

    // MARK: - 对外状态

    @Published var devices: [Discovered] = []
    @Published var phase: Phase = .idle
    @Published var status = "待机"
    @Published var log: [String] = []
    @Published var readyForButtonPress = false
    @Published var credential: Credential?
    @Published var authParamHex = ""
    @Published var snHex = ""
    @Published var currentName = ""
    @Published var scanning = false

    /// 设备列表按信号从强到弱排序
    var sortedDevices: [Discovered] {
        devices.sorted { $0.rssi > $1.rssi }
    }

    // MARK: - 内部状态（对齐 DashX 字段命名）

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var assembler = VehicleBLEFrameAssembler(encrypted: true)
    private var crypto = V2Crypto()
    private var nameBytes = Data()
    private var authParameter: Data?
    private var serialNumber: Data?
    private var attemptVehicle: NinebotVehicle?
    private var candidateKeys: [Data] = []
    private var currentKey: Data?
    private var authenticated = false
    private var wantsSession = false
    private var disconnecting = false
    private var autoPairOnPrecomm = false
    private var epoch = 0
    private var retries = 0
    private var pairingAckWaitRetries = 0
    private var pairingDeadline: UInt64 = 0
    private var reconnectCount = 0

    private var retryTask: DispatchWorkItem?
    private var deadlineTask: DispatchWorkItem?
    private var writeWatchdog: DispatchWorkItem?
    private var reconnectTask: DispatchWorkItem?

    private var outgoing: [Outgoing] = []
    private var queuedBytes = 0
    private var invalidPacketCount = 0

    private let keyStore = NinebotVehicleKeyStore()
    private var seen: [UUID: Discovered] = [:]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: - 日志

    private func logBLE(_ text: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let line = "[\(stamp)] \(text)"
        let append = { self.log.append(line); if self.log.count > 400 { self.log.removeFirst(self.log.count - 400) } }
        if Thread.isMainThread { append() } else { DispatchQueue.main.async(execute: append) }
        #if DEBUG
        print(line)
        #endif
    }

    private func setPhase(_ new: Phase, _ message: String) {
        let apply = { self.phase = new; self.status = message }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    // MARK: - 扫描

    func startScan() {
        guard central.state == .poweredOn else {
            logBLE("蓝牙未就绪，state=\(central.state.rawValue)")
            return
        }
        seen.removeAll()
        devices = []
        scanning = true
        logBLE("开始扫描（允许重复包，按信号强到弱排序）")
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScan() {
        central.stopScan()
        scanning = false
        logBLE("停止扫描，共 \(devices.count) 台")
    }

    // MARK: - 连接

    func connect(_ item: Discovered) {
        guard central.state == .poweredOn else { return }
        resetAttempt()
        wantsSession = true
        autoPairOnPrecomm = false
        reconnectCount = 0
        credential = nil

        let adv = item.adv
        let vehicle = NinebotVehicle(id: item.id,
                                     name: item.name,
                                     protocolVersion: adv?.protocolVersion ?? 0,
                                     serialLength: adv?.serialNumberLength)
        attemptVehicle = vehicle
        nameBytes = Data(vehicle.name.utf8.suffix(16))
        currentName = vehicle.name
        logBLE("发起连接 \(vehicle.name) · v\(vehicle.protocolVersion) · advSNLen=\(vehicle.serialLength.map(String.init) ?? "nil") · state=\(item.peripheral.state.rawValue)")

        if !Advertisement.canAttemptLocalAuthentication(version: vehicle.protocolVersion) {
            logBLE("⚠️ 广播未解析出 v2/v3（解析错误=\(item.parseError ?? "无")），仍尝试连接")
        }

        let p = item.peripheral
        peripheral = p
        p.delegate = self
        setPhase(.connecting, "正在连接 \(vehicle.name)…")
        central.connect(p)
        armDeadline(seconds: 15) { $0.fail("蓝牙连接超时。", retryable: true) }
    }

    func disconnect() {
        retryTask?.cancel()
        deadlineTask?.cancel()
        writeWatchdog?.cancel()
        reconnectTask?.cancel()
        retryTask = nil; deadlineTask = nil; writeWatchdog = nil; reconnectTask = nil
        wantsSession = false
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        resetAttempt()
        setPhase(.idle, "已断开")
    }

    // MARK: - 配对 / 认证（对外入口）

    /// 建立本机配对：生成 32 字节候选密钥并下发 0x5C，等车机进入配对态再按 P 键
    func beginPairing(forceNew: Bool = true) {
        guard let selection = attemptVehicle, let authParam = authParameter else {
            logBLE("⚠️ 还没有 authParam，先完成 0x5B")
            return
        }
        deadlineTask?.cancel()
        retryTask?.cancel()
        do {
            let key = try keyStore.prepareCandidate(for: selection.id, forceNew: forceNew)
            candidateKeys.removeAll()
            currentKey = key
            wantsSession = true
            try crypto.setKey(nameBytes, authParam)
            readyForButtonPress = false
            pairingAckWaitRetries = 0
            pairingDeadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
            setPhase(.pairing, "正在等待车机进入配对状态（约 5–8 秒），请先不要按 P 键…")
            logBLE("开始 0x5C SET_PWD：keyLen=\(key.count)B · snLen=\(serialNumber?.count ?? 0)B")
            try send(command: 0x5C, destination: 0x04, payload: key)
            schedulePairingRetry()
        } catch {
            fail("无法开始配对：\(error.localizedDescription)", retryable: false)
        }
    }

    /// 用已知密码走 0x5D 验证（需先完成 0x5B 拿到 authParam 与 SN）
    func authenticateExisting(pwdHex: String) {
        guard authParameter != nil, serialNumber != nil else {
            logBLE("⚠️ 先完成 0x5B 再来验证已有密码")
            return
        }
        guard let key = Hex.data(pwdHex) else {
            logBLE("⚠️ 密码格式不对，需要偶数长度 hex（16 或 32 字节）")
            return
        }
        beginAuthentication(with: key)
    }

    // MARK: - 连接生命周期（对齐 DashX connectPeripheral / discover）

    private func discover(_ item: CBPeripheral) {
        guard isCurrent(item), !disconnecting, wantsSession else { return }
        deadlineTask?.cancel()
        setPhase(.discovering, "正在查找指令服务和通知通道…")
        logBLE("蓝牙已连接，开始发现服务 6E400001（B5A3 基址）")
        item.discoverServices([Self.serviceID])
        armDeadline(seconds: 12) { $0.fail("蓝牙服务发现或通知启用超时。", retryable: true) }
    }

    /// 对齐 DashX beginPrecommunication()
    private func beginPrecommunication() {
        guard wantsSession, !disconnecting, let selection = attemptVehicle else { return }
        deadlineTask?.cancel()
        assembler.reset()
        crypto = V2Crypto()
        crypto.resetSerial()
        do {
            try crypto.setKey(nameBytes, nil)
        } catch {
            fail("派生 PRE_COMM 密钥失败：\(error.localizedDescription)", retryable: false)
            return
        }
        // 先把已保存的候选密钥读出来：0x5B 回包 index != 0 时要走 0x5D
        do {
            let record = try keyStore.load(for: selection.id)
            candidateKeys = autoPairOnPrecomm ? [] : record.authenticationCandidates
        } catch {
            candidateKeys = []
            logBLE("钥匙串读取失败：\(error.localizedDescription)")
        }
        logBLE("开始 0x5B PRE_COMM：nameLen=\(nameBytes.count) · candidates=\(candidateKeys.count) · autoPair=\(autoPairOnPrecomm)")
        retries = 0
        setPhase(.preparing, "正在读取车辆认证参数…")
        do {
            try send(command: 0x5B, destination: 0x04)
            scheduleHandshakeRetry(for: .preparing)
        } catch {
            fail("读取认证参数失败：\(error.localizedDescription)", retryable: false)
        }
    }

    /// 对齐 DashX beginAuthentication(with:)
    private func beginAuthentication(with key: Data) {
        guard let authParam = authParameter, let serial = serialNumber else { return }
        do {
            retryTask?.cancel()
            retries = 0
            currentKey = key
            try crypto.setKey(key, authParam)
            logBLE("开始 0x5D AUTH：keyLen=\(key.count)B · snLen=\(serial.count)B")
            setPhase(.authenticating, "正在用密钥认证…")
            try send(command: 0x5D, destination: 0x04, payload: serial)
            scheduleHandshakeRetry(for: .authenticating)
        } catch {
            fail("认证指令发送失败：\(error.localizedDescription)", retryable: false)
        }
    }

    // MARK: - 发送（对齐 DashX send + pumpWrites）

    private func send(command: UInt8, destination: UInt8, index: UInt8 = 0, payload: Data = Data()) throws {
        guard let peripheral, peripheral.state == .connected, writeCharacteristic != nil else {
            throw SessionError.message("蓝牙发送通道尚未就绪。")
        }
        let frame = VehicleBLEFrame(src: 0x3E, dst: destination, command: command,
                                    index: index, payload: payload)
        guard VehicleNavigationPolicy.permits(frame,
                                              pairing: phase == .pairing,
                                              authenticated: authenticated,
                                              wantsNavigation: false) else {
            throw SessionError.message("当前会话不允许发送 cmd=0x\(Hex.byte(command)) payload=\(payload.count)B（phase=\(phase.rawValue)）")
        }
        let plain = try frame.encode()
        let wire = try crypto.encrypt(plain)
        logBLE("TX dst=0x\(Hex.byte(destination)) cmd=0x\(Hex.byte(command)) idx=0x\(Hex.byte(index)) payloadLen=\(payload.count) wireLen=\(wire.count) canWriteNR=\(peripheral.canSendWriteWithoutResponse)")
        guard outgoing.count < 16, queuedBytes + wire.count <= 4096 else {
            throw SessionError.message("蓝牙发送队列拥塞。")
        }
        outgoing.append(Outgoing(data: wire, offset: 0))
        queuedBytes += wire.count
        pumpWrites()
    }

    private func pumpWrites() {
        guard let peripheral, peripheral.state == .connected,
              let characteristic = writeCharacteristic, !disconnecting else { return }
        let maximum = peripheral.maximumWriteValueLength(for: .withoutResponse)
        guard maximum > 0 else {
            fail("蓝牙协商的写入长度无效。", retryable: false)
            return
        }
        while peripheral.canSendWriteWithoutResponse && !outgoing.isEmpty {
            var first = outgoing[0]
            let end = min(first.data.count, first.offset + maximum)
            let chunk = first.data.subdata(in: first.offset..<end)
            peripheral.writeValue(chunk, for: characteristic, type: .withoutResponse)
            first.offset = end
            queuedBytes -= chunk.count
            if first.offset == first.data.count { outgoing.removeFirst() } else { outgoing[0] = first }
        }
        writeWatchdog?.cancel()
        writeWatchdog = nil
        if !outgoing.isEmpty { scheduleWriteWatchdog() }
    }

    private func scheduleWriteWatchdog() {
        writeWatchdog?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, !self.outgoing.isEmpty else { return }
            self.logBLE("⚠️ 写入通道 2 秒无进展，清空队列（\(self.queuedBytes)B）")
            self.outgoing.removeAll()
            self.queuedBytes = 0
        }
        writeWatchdog = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    // MARK: - 收帧处理（对齐 DashX handle）

    private func handle(_ frame: VehicleBLEFrame) {
        logBLE("RX src=0x\(Hex.byte(frame.src)) dst=0x\(Hex.byte(frame.dst)) cmd=0x\(Hex.byte(frame.command)) idx=0x\(Hex.byte(frame.index)) len=\(frame.payload.count) phase=\(phase.rawValue)")
        guard frame.dst == 0x3E, !disconnecting else { return }
        guard frame.src == 0x04 else { return }
        do {
            switch (phase, frame.command) {
            case (.preparing, 0x5B):
                let remaining = frame.payload.count - 16
                let advLen = attemptVehicle?.serialLength
                let serialLength: Int
                if let advLen, advLen > 0, advLen <= 64, remaining >= advLen {
                    serialLength = advLen
                } else if remaining > 0, remaining <= 64 {
                    serialLength = remaining
                } else {
                    serialLength = 14
                }
                logBLE("0x5B 回包：idx=\(frame.index) · payloadLen=\(frame.payload.count) · rem=\(remaining) · advSNLen=\(advLen.map(String.init) ?? "nil") · usedSNLen=\(serialLength)")
                guard serialLength > 0, serialLength <= 64,
                      frame.payload.count >= 16 + serialLength else {
                    fail("车辆返回的认证信息长度无效。", retryable: false)
                    return
                }
                retryTask?.cancel()
                let authParam = Data(frame.payload.prefix(16))
                let serial = Data(frame.payload.dropFirst(16).prefix(serialLength))
                authParameter = authParam
                serialNumber = serial
                try crypto.setAuthParam(authParam)
                crypto.startSerial()
                authParamHex = Hex.of(authParam)
                snHex = Hex.of(serial)

                if frame.index != 0, !candidateKeys.isEmpty {
                    let next = candidateKeys.removeFirst()
                    logBLE("车端 idx=\(frame.index) → 已有候选密钥，改走 0x5D 认证")
                    beginAuthentication(with: next)
                } else {
                    if autoPairOnPrecomm {
                        autoPairOnPrecomm = false
                        logBLE("自动重连重试：直接下发 0x5C")
                        beginPairing(forceNew: false)
                    } else {
                        wantsSession = false
                        setPhase(.needsPairing, "已读到认证参数。点「建立本机配对」下发新密钥。")
                    }
                }

            case (.pairing, 0x5C):
                if frame.index == 1, let key = currentKey, let selection = attemptVehicle {
                    retryTask?.cancel()
                    readyForButtonPress = false
                    logBLE("0x5C 已收到车端确认（idx=1），切入 0x5D 认证")
                    try keyStore.acknowledgeWrite(key, for: selection.id)
                    candidateKeys.removeAll()
                    beginAuthentication(with: key)
                } else if frame.index == 0, !readyForButtonPress {
                    readyForButtonPress = true
                    pairingAckWaitRetries = 0
                    pairingDeadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
                    logBLE("车机已进入配对确认状态（0x5C idx=0），现在请按 P 键")
                    #if canImport(UIKit)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    #endif
                    setPhase(.pairing, "车机已就绪！请现在短按一下车上的 P 键确认配对。")
                }

            case (.authenticating, 0x5D):
                retryTask?.cancel()
                if frame.index == 1, let key = currentKey, let selection = attemptVehicle {
                    try keyStore.confirmAuthentication(key, for: selection.id)
                    authenticated = true
                    candidateKeys.removeAll()
                    logBLE("0x5D 认证成功 ✔")
                    let cred = Credential(sn: snHex,
                                          pwdHex: Hex.of(key),
                                          btName: selection.name,
                                          authParamHex: authParamHex,
                                          protocolVersion: selection.protocolVersion,
                                          model: nil,
                                          createdAt: Date(),
                                          source: "0x5C 本机配对")
                    credential = cred
                    setPhase(.done, "配对成功：\(key.count) 字节凭证已生成")
                    logBLE("凭证 = \(Hex.of(key))")
                    wantsSession = false
                    finishDisconnect(message: nil)
                } else {
                    logBLE("0x5D 被车端拒绝：idx=\(frame.index)")
                    authenticationFailed("车辆未接受这个密钥。")
                }

            default:
                break
            }
        } catch {
            fail("认证处理失败：\(error.localizedDescription)", retryable: false)
        }
    }

    // MARK: - 重试（对齐 DashX scheduleHandshakeRetry / schedulePairingRetry）

    private func scheduleHandshakeRetry(for expected: Phase) {
        retryTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.phase == expected,
                  self.wantsSession, !self.disconnecting else { return }
            guard self.outgoing.isEmpty else {
                self.scheduleHandshakeRetry(for: expected)
                return
            }
            guard self.retries < 2 else {
                if expected == .authenticating {
                    self.authenticationFailed("车辆密钥认证超时。")
                } else {
                    self.fail("读取车辆认证参数超时。", retryable: true)
                }
                return
            }
            self.retries += 1
            do {
                switch expected {
                case .preparing:
                    try self.send(command: 0x5B, destination: 0x04)
                case .authenticating:
                    guard let serial = self.serialNumber else { return }
                    try self.send(command: 0x5D, destination: 0x04, payload: serial)
                default:
                    return
                }
                self.scheduleHandshakeRetry(for: expected)
            } catch {
                self.fail("蓝牙重试发送失败。", retryable: true)
            }
        }
        retryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: task)
    }

    private func schedulePairingRetry() {
        retryTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured, self.phase == .pairing, self.wantsSession else { return }
            if DispatchTime.now().uptimeNanoseconds >= self.pairingDeadline {
                self.readyForButtonPress = false
                self.currentKey = nil
                self.wantsSession = false
                self.setPhase(.needsPairing, "等待 P 键确认超时。请重新点「建立本机配对」。")
                return
            }
            if !self.readyForButtonPress {
                self.pairingAckWaitRetries += 1
                if self.pairingAckWaitRetries >= 8 {
                    self.logBLE("连续 8 次 0x5C 未收到车机就绪回包（idx=0），自动重连重试配对")
                    self.autoPairOnPrecomm = true
                    self.fail("车机未响应配对请求，正在自动重连重试…", retryable: true)
                    return
                }
            }
            do {
                if self.outgoing.isEmpty, let key = self.currentKey {
                    try self.send(command: 0x5C, destination: 0x04, payload: key)
                }
                self.schedulePairingRetry()
            } catch {
                self.fail("配对发送失败。", retryable: false)
            }
        }
        retryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    private func armDeadline(seconds: Double, action: @escaping (NinebotSession) -> Void) {
        deadlineTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured else { return }
            action(self)
        }
        deadlineTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    // MARK: - 失败与收尾

    private func authenticationFailed(_ message: String) {
        retryTask?.cancel()
        authenticated = false
        logBLE("❌ \(message)")
        setPhase(.needsPairing, message)
    }

    private func fail(_ message: String, retryable: Bool) {
        retryTask?.cancel()
        deadlineTask?.cancel()
        writeWatchdog?.cancel()
        logBLE("❌ \(message)")
        if retryable, reconnectCount < 2, let item = peripheral, attemptVehicle != nil {
            reconnectCount += 1
            setPhase(.failed, message + "（2 秒后自动重连重试 \(reconnectCount)/2）")
            scheduleReconnect(item)
            return
        }
        setPhase(.failed, message)
    }

    private func scheduleReconnect(_ item: CBPeripheral) {
        reconnectTask?.cancel()
        let captured = epoch
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == captured else { return }
            self.logBLE("自动重连：\(self.attemptVehicle?.name ?? item.name ?? "?")")
            self.wantsSession = true
            self.autoPairOnPrecomm = self.autoPairOnPrecomm
            item.delegate = self
            self.peripheral = item
            self.central.connect(item)
            self.armDeadline(seconds: 15) { $0.fail("蓝牙连接超时。", retryable: true) }
        }
        reconnectTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: task)
    }

    private func finishDisconnect(message: String?) {
        retryTask?.cancel()
        deadlineTask?.cancel()
        writeWatchdog?.cancel()
        wantsSession = false
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        if let message { logBLE(message) }
    }

    private func resetAttempt() {
        epoch &+= 1
        deadlineTask?.cancel(); retryTask?.cancel(); writeWatchdog?.cancel(); reconnectTask?.cancel()
        deadlineTask = nil; retryTask = nil; writeWatchdog = nil; reconnectTask = nil
        outgoing.removeAll()
        queuedBytes = 0
        assembledClear()
        crypto = V2Crypto()
        crypto.resetSerial()
        authParameter = nil
        serialNumber = nil
        authenticated = false
        currentKey = nil
        candidateKeys.removeAll()
        retries = 0
        pairingAckWaitRetries = 0
        readyForButtonPress = false
        invalidPacketCount = 0
        disconnecting = false
        authParamHex = ""
        snHex = ""
    }

    private func assembledClear() {
        assembler = VehicleBLEFrameAssembler(encrypted: true)
    }

    private func isCurrent(_ item: CBPeripheral) -> Bool {
        peripheral?.identifier == item.identifier
    }
}

// MARK: - CBCentralManagerDelegate

extension NinebotSession: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        logBLE("蓝牙状态 = \(central.state.rawValue)")
        if central.state != .poweredOn { scanning = false }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard RSSI.intValue != 127 else { return }
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        var adv: Advertisement?
        var parseError: String?
        if let mfg {
            do {
                adv = try Advertisement.parse(manufacturerData: mfg)
            } catch {
                parseError = error.localizedDescription
            }
        }
        let entry = Discovered(id: peripheral.identifier,
                               peripheral: peripheral,
                               name: localName,
                               peripheralName: peripheral.name,
                               rssi: RSSI.intValue,
                               adv: adv,
                               parseError: parseError)
        seen[entry.id] = entry
        devices = Array(seen.values)
        if let a = adv {
            logBLE("发现 \(entry.displayName) · mfg=0x\(String(format: "%04X", Int(a.manufacturerID))) · v\(a.protocolVersion) · model=\(a.model.map(String.init) ?? "—") · advSNLen=\(a.serialNumberLength.map(String.init) ?? "nil") · \(RSSI.intValue)dBm")
        } else if !localName.isEmpty {
            logBLE("发现 \(entry.displayName) · \(RSSI.intValue)dBm（非九号广播）")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else { return }
        logBLE("已连接 \(attemptVehicle?.name ?? peripheral.name ?? "?")")
        discover(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard isCurrent(peripheral) else { return }
        fail("连接失败：\(error?.localizedDescription ?? "未知")", retryable: true)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard isCurrent(peripheral) else { return }
        writeCharacteristic = nil
        notifyCharacteristic = nil
        if wantsSession, !disconnecting {
            logBLE("意外断开：\(error?.localizedDescription ?? "对端主动断开")")
            fail("蓝牙已断开。", retryable: true)
        } else {
            setPhase(.idle, "已断开")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension NinebotSession: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral), !disconnecting else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) else {
            let uuids = peripheral.services?.map { $0.uuid.uuidString }.joined(separator: ",") ?? "none"
            logBLE("服务发现失败：err=\(error?.localizedDescription ?? "无") · services=[\(uuids)]")
            fail("未发现九号指令服务（6E400001-B5A3-…）。", retryable: false)
            return
        }
        logBLE("已发现 6E400001 服务（B5A3 基址），查找读写特征")
        peripheral.discoverCharacteristics([Self.writeID, Self.notifyID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard isCurrent(peripheral), !disconnecting, service.uuid == Self.serviceID else { return }
        let listed = (service.characteristics ?? []).map {
            "\($0.uuid.uuidString)(0x\(String($0.properties.rawValue, radix: 16)))"
        }.joined(separator: " ")
        logBLE("特征列表：\(listed)")
        guard error == nil,
              let write = service.characteristics?.first(where: { $0.uuid == Self.writeID }),
              write.properties.contains(.writeWithoutResponse),
              let notify = service.characteristics?.first(where: { $0.uuid == Self.notifyID }),
              notify.properties.contains(.notify) || notify.properties.contains(.indicate) else {
            logBLE("特征发现失败：err=\(error?.localizedDescription ?? "无")")
            fail("指令服务缺少写入或通知能力（DashX 要求 writeWithoutResponse + notify）。", retryable: false)
            return
        }
        writeCharacteristic = write
        notifyCharacteristic = notify
        let maxLen = peripheral.maximumWriteValueLength(for: .withoutResponse)
        logBLE("特征就绪：maxWriteNR=\(maxLen) · isNotifying=\(notify.isNotifying)")
        if notify.isNotifying { beginPrecommunication() } else { peripheral.setNotifyValue(true, for: notify) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral), !disconnecting, characteristic === notifyCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            logBLE("开启通知失败：err=\(error?.localizedDescription ?? "无") · isNotifying=\(characteristic.isNotifying)")
            fail("蓝牙通知已关闭或启用失败。", retryable: true)
            return
        }
        logBLE("BLE 通知已启用")
        if phase == .discovering { beginPrecommunication() }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral), !disconnecting, characteristic === notifyCharacteristic else { return }
        guard error == nil, let data = characteristic.value else {
            logBLE("读取通知值失败：err=\(error?.localizedDescription ?? "无")")
            fail("读取蓝牙通知失败。", retryable: true)
            return
        }
        logBLE("NOTIFY 原始 \(data.count)B \(Hex.of(data))")
        let captured = epoch
        let frames = assembler.append(data)
        if frames.isEmpty, assembler.bufferedByteCount > 0 {
            logBLE("  残包 \(assembler.bufferedByteCount)B，等下一包")
        }
        for wire in frames {
            guard epoch == captured, !disconnecting else { return }
            do {
                let plain = try crypto.decrypt(wire)
                let frame = try VehicleBLEFrame.decode(plain)
                invalidPacketCount = 0
                handle(frame)
            } catch {
                invalidPacketCount += 1
                logBLE("解密/解析失败 #\(invalidPacketCount)：\(error.localizedDescription) · wire=\(Hex.of(wire))")
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else { return }
        pumpWrites()
    }
}
