//
//  NinebotTelemetryView.swift
//  mini-ninebot
//
//  数据与连接逻辑 100% 由 NinebotDash 的 DashboardController 提供
//  （App/DashApp/DashboardController.swift 原样移植，未做任何改动）。
//  本文件只负责排版与「投屏出口三选一」的互斥切换。
//

import SwiftUI
import UIKit

// MARK: - 投屏出口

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
        case .off: return "只在本机看仪表"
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

// MARK: - 页面

struct NinebotTelemetryView: View {
    @StateObject private var controller = DashboardController()

    @State private var castOutput: NinebotCastOutput = .off
    @State private var previewImage: CGImage?
    @State private var showPairing = false
    @State private var showCarPlay = false
    @State private var showLogs = false
    @State private var revealKey = false
    @State private var manualSN = ""
    @State private var manualKey = ""
    @State private var manualName = ""
    @State private var speedHistory: [Double] = []
    @State private var scanning = false

    private let accent = Color(red: 0.13, green: 0.82, blue: 0.28)

    private var telemetry: VehicleBLETelemetry { controller.bleTelemetry }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                connectionCard
                telemetryCard
                castCard
                credentialCard
                logCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("遥测")
        .navigationBarTitleDisplayMode(.inline)
        .scrollIndicators(.hidden)
        .onAppear {
            controller.onPreviewImage = { image in previewImage = image }
            if castOutput == .instrument, !controller.isStreamingToNinebot {
                controller.startNinebotStreaming()
            }
        }
        .onChange(of: controller.bleTelemetry.speedKmh) { _, newValue in
            guard let speed = newValue else { return }
            speedHistory.append(speed)
            if speedHistory.count > 60 { speedHistory.removeFirst(speedHistory.count - 60) }
        }
        .onChange(of: castOutput) { _, newValue in
            apply(castOutput: newValue)
        }
        .sheet(isPresented: $showPairing) {
            NinebotPairingSheet { sn, key, name in
                manualSN = sn
                manualKey = key
                manualName = name
                controller.saveBLECredentials(
                    NinebotBLECredentials(sn: sn, bleKeyHex: key, preferredDeviceName: name)
                )
            }
        }
        .fullScreenCover(isPresented: $showCarPlay, onDismiss: {
            if castOutput == .carPlay { castOutput = .off }
        }) {
            NinebotCarPlayHost { showCarPlay = false }
                .ignoresSafeArea()
        }
    }

    // MARK: 出口切换（互斥）

    private func apply(castOutput output: NinebotCastOutput) {
        switch output {
        case .off:
            if controller.isStreamingToNinebot { controller.stopNinebotStreaming() }
            showCarPlay = false
        case .instrument:
            showCarPlay = false
            if !controller.isStreamingToNinebot { controller.startNinebotStreaming() }
        case .carPlay:
            // 与仪表投屏互斥：先停掉车机推流，再进 CarPlay
            if controller.isStreamingToNinebot {
                controller.stopNinebotStreaming(sendBLEStop: true, recordManualStop: false)
            }
            showCarPlay = true
        }
    }

    // MARK: 车辆连接

    private var connectionCard: some View {
        NinebotCard(title: "车辆连接", systemImage: "antenna.radiowaves.left.and.right", accessory: AnyView(statusChip)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "car.side.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(controller.bleState.isConnected ? accent : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(controller.bleCredentials?.sn ?? "未绑定车辆")
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                        Text(controller.bleState.statusText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button {
                        controller.toggleBLEConnection()
                    } label: {
                        Label(
                            controller.bleState.isConnected ? "断开" : "连接车辆",
                            systemImage: controller.bleState.isConnected ? "xmark.circle" : "bolt.horizontal.circle.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.bleState.isConnected ? .gray : accent)
                    .disabled(!(controller.bleCredentials?.isConfigured ?? false))

                    Button {
                        if scanning {
                            controller.stopBLEScan()
                        } else {
                            controller.startBLEScan()
                        }
                        scanning.toggle()
                    } label: {
                        Label(scanning ? "停止扫描" : "扫描", systemImage: "dot.radiowaves.left.and.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .font(.system(size: 14, weight: .semibold))

                if scanning && !controller.discoveredBLEDevices.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(controller.discoveredBLEDevices.prefix(6)) { device in
                            Button {
                                manualSN = device.name
                                manualName = device.name
                                controller.stopBLEScan()
                                scanning = false
                            } label: {
                                HStack {
                                    Text(device.name)
                                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                                    if device.looksLikeNinebotSN {
                                        Text("九号")
                                            .font(.system(size: 10, weight: .bold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(accent.opacity(0.16), in: Capsule())
                                            .foregroundStyle(accent)
                                    }
                                    Spacer()
                                    Text("\(device.rssi) dBm")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                }

                Divider()

                HStack {
                    Text("车型档位")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("车型档位", selection: Binding(
                        get: { controller.vehicleProfile.preset },
                        set: { preset in
                            switch preset {
                            case .scooterGT3Series: controller.updateVehicleProfile(.scooterGT3)
                            case .mainstreamTwoWheeler: controller.updateVehicleProfile(.defaultTwoWheeler)
                            case .custom: break
                            }
                        }
                    )) {
                        Text(NinebotVehicleProfile.Preset.mainstreamTwoWheeler.displayName)
                            .tag(NinebotVehicleProfile.Preset.mainstreamTwoWheeler)
                        Text(NinebotVehicleProfile.Preset.scooterGT3Series.displayName)
                            .tag(NinebotVehicleProfile.Preset.scooterGT3Series)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }
        }
    }

    private var statusChip: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(controller.bleState.isConnected ? accent : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(controller.bleState.isConnected ? "已连接" : "未连接")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 实时遥测

    private var telemetryCard: some View {
        NinebotCard(title: "实时遥测", systemImage: "gauge.with.dots.needle.67percent", accessory: AnyView(speedChip)) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.0f", telemetry.speedKmh ?? 0))
                        .font(.system(size: 56, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(controller.bleState.isConnected ? accent : Color.secondary)
                    Text("km/h")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                sparkline
                    .frame(height: 34)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 12) {
                    metric("功率", value: telemetry.powerWatts.map { String(format: "%.0f", $0) } ?? "—", unit: "W")
                    metric("电量", value: telemetry.batteryPercent.map { "\($0)" } ?? "—", unit: "%")
                    metric("电压", value: telemetry.packVoltageVolts.map { String(format: "%.1f", $0) } ?? "—", unit: "V")
                    metric("续航", value: telemetry.preferredRangeKm.map { String(format: "%.1f", $0) } ?? "—", unit: "km")
                    metric("本次里程", value: telemetry.tripDistanceKm.map { String(format: "%.1f", $0) } ?? "—", unit: "km")
                    metric("极速", value: telemetry.tripMaxSpeedKmh.map { String(format: "%.0f", $0) } ?? "—", unit: "km/h")
                }
            }
        }
    }

    private var speedChip: some View {
        Text(controller.activeTelemetrySource == .vehicleBLE ? "车辆蓝牙" : "本机")
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            .foregroundStyle(.secondary)
    }

    private var sparkline: some View {
        GeometryReader { geo in
            let values = speedHistory
            let maxValue = max(values.max() ?? 1, 1)
            Path { path in
                guard values.count > 1 else { return }
                for (index, value) in values.enumerated() {
                    let x = geo.size.width * CGFloat(index) / CGFloat(values.count - 1)
                    let y = geo.size.height * (1 - CGFloat(value / maxValue))
                    if index == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(accent.opacity(0.75), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
    }

    private func metric(_ title: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(unit)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 仪表与投屏

    private var castCard: some View {
        NinebotCard(title: "仪表与投屏", systemImage: "rectangle.on.rectangle", accessory: AnyView(EmptyView())) {
            VStack(alignment: .leading, spacing: 14) {
                preview

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(DashboardTheme.allCases) { theme in
                            Button {
                                controller.selectedTheme = theme
                            } label: {
                                Text(theme.displayName)
                                    .font(.system(size: 12, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        controller.selectedTheme == theme
                                            ? AnyShapeStyle(accent.opacity(0.18))
                                            : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(controller.selectedTheme == theme ? accent : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }

                HStack {
                    Text("车机屏幕")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("车机屏幕", selection: Binding(
                        get: { controller.dashboardModel },
                        set: { controller.switchDashboardModel($0) }
                    )) {
                        Text("4.3 寸").tag(NinebotDashboardModel.fourThreeInch)
                        Text("5 寸").tag(NinebotDashboardModel.fiveInch)
                        Text("7 寸").tag(NinebotDashboardModel.sevenInch)
                        Text("Zeeho 6.2").tag(NinebotDashboardModel.zeehoSixTwoInch)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }

                HStack(spacing: 8) {
                    ForEach(NinebotCastOutput.allCases) { output in
                        Button {
                            castOutput = output
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: output.systemImage)
                                    .font(.system(size: 15, weight: .semibold))
                                Text(output.title)
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                castOutput == output
                                    ? AnyShapeStyle(accent.opacity(0.16))
                                    : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                            .foregroundStyle(castOutput == output ? accent : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text(castOutput.detail + "（与仪表投屏互斥，只能开一个）")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)

                HStack {
                    Text("仪表 IP")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    TextField("192.168.1.1", text: $controller.targetIP)
                        .font(.system(size: 13, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                HStack(spacing: 14) {
                    statText("帧", "\(controller.streamStats.framesSent)")
                    statText("码率", "\(controller.streamStats.activeBitrateKbps) kbps")
                    statText("状态", controller.streamStats.statusText)
                }
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let previewImage {
            Image(decorative: previewImage, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(.secondarySystemGroupedBackground))
                .frame(height: 120)
                .overlay(
                    Text("等待仪表画面")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                )
        }
    }

    private func statText(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
    }

    // MARK: 蓝牙凭证

    private var credentialCard: some View {
        NinebotCard(title: "蓝牙凭证", systemImage: "key.horizontal", accessory: AnyView(EmptyView())) {
            VStack(alignment: .leading, spacing: 10) {
                if let credentials = controller.bleCredentials {
                    HStack(spacing: 6) {
                        Text(credentials.sn)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                        Text("密钥 \(revealKey ? credentials.bleKeyHex : credentials.maskedBLEKey)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(revealKey ? "隐藏" : "显示") { revealKey.toggle() }
                            .font(.system(size: 11))
                    }
                }

                TextField("车辆 SN", text: $manualSN)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()

                TextField("蓝牙密钥（16 / 32 字节 hex）", text: $manualKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                TextField("车辆广播名（可留空，默认用 SN）", text: $manualName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                HStack(spacing: 8) {
                    Button {
                        controller.saveBLECredentials(
                            NinebotBLECredentials(
                                sn: manualSN,
                                bleKeyHex: manualKey,
                                preferredDeviceName: manualName.isEmpty ? nil : manualName
                            )
                        )
                    } label: {
                        Label("保存凭证", systemImage: "checkmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)

                    Button {
                        showPairing = true
                    } label: {
                        Label("配对获取", systemImage: "link.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .font(.system(size: 13, weight: .semibold))

                if controller.bleCredentials != nil {
                    Button(role: .destructive) {
                        controller.clearBLECredentials()
                        manualSN = ""
                        manualKey = ""
                        manualName = ""
                    } label: {
                        Label("清除凭证", systemImage: "trash")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }

                Text("配对会写入车辆密码（0x5C），完成后官方九号出行需重新配对。遥测本身只读。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 日志

    private var logCard: some View {
        NinebotCard(title: "日志", systemImage: "text.alignleft", accessory: AnyView(
            Button(showLogs ? "收起" : "展开") { showLogs.toggle() }
                .font(.system(size: 11))
        )) {
            VStack(alignment: .leading, spacing: 6) {
                if showLogs {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(controller.logs.suffix(120).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                } else if let last = controller.logs.last {
                    Text(last)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else {
                    Text("暂无日志")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - 卡片容器

struct NinebotCard<Content: View>: View {
    let title: String
    let systemImage: String
    let accessory: AnyView
    let content: Content

    init(
        title: String,
        systemImage: String,
        accessory: AnyView,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                accessory
            }
            content
        }
        .padding(14)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}
