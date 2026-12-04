//
//  NinebotTelemetryView.swift
//  mini-ninebot
//
//  连接与遥测全部由 NinebotDash 的 DashboardController 提供
//  （App/DashApp/DashboardController.swift 原样移植，未改逻辑）。
//  本文件只负责排版：蓝牙连接折叠成小模块、手动选车、手动输入凭证，
//  以及「仪表投屏 / CarPlay」二选一。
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
    @State private var showCarPlay = false
    @State private var showLogs = false
    @State private var bluetoothExpanded = false
    @State private var scanning = false
    @State private var revealKey = false
    @State private var manualSN = ""
    @State private var manualKey = ""
    @State private var manualName = ""
    @State private var speedHistory: [Double] = []

    private let accent = Color(red: 0.13, green: 0.82, blue: 0.28)

    private var telemetry: VehicleBLETelemetry { controller.bleTelemetry }

    private var boundSN: String? {
        guard let sn = controller.bleCredentials?.sn, !sn.isEmpty else { return nil }
        return sn
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                bluetoothModule
                telemetryCard
                castCard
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
            if manualSN.isEmpty, let sn = boundSN { manualSN = sn }
            if manualName.isEmpty, let name = controller.bleCredentials?.preferredDeviceName {
                manualName = name
            }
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
            if controller.isStreamingToNinebot {
                controller.stopNinebotStreaming(sendBLEStop: true, recordManualStop: false)
            }
            showCarPlay = true
        }
    }

    // MARK: 蓝牙（可折叠小模块）

    private var bluetoothModule: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { bluetoothExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bolt.horizontal.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(controller.bleState.isConnected ? accent : Color.secondary)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(boundSN ?? "车辆蓝牙")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                        Text(controller.bleState.statusText)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Circle()
                        .fill(controller.bleState.isConnected ? accent : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(bluetoothExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
            .buttonStyle(.plain)

            if bluetoothExpanded {
                Divider().padding(.horizontal, 14)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Button {
                            if controller.bleState.isConnected {
                                controller.toggleBLEConnection()
                            } else {
                                saveCredentials(connect: true)
                            }
                        } label: {
                            Label(
                                controller.bleState.isConnected ? "断开" : "保存并连接",
                                systemImage: controller.bleState.isConnected ? "xmark.circle" : "bolt.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(controller.bleState.isConnected ? .gray : accent)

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
                    .font(.system(size: 13, weight: .semibold))

                    if scanning && !controller.discoveredBLEDevices.isEmpty {
                        VStack(spacing: 2) {
                            ForEach(controller.discoveredBLEDevices.prefix(8)) { device in
                                Button {
                                    manualSN = device.name
                                    manualName = device.name
                                    controller.stopBLEScan()
                                    scanning = false
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(device.name)
                                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.primary)
                                        if device.looksLikeNinebotSN {
                                            Text("九号")
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(accent.opacity(0.16), in: Capsule())
                                                .foregroundStyle(accent)
                                        }
                                        Spacer()
                                        Text("\(device.rssi)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 9))
                    }

                    TextField("车辆 SN（广播名一致时直接选车即可）", text: $manualSN)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()

                    TextField("蓝牙密钥（16 / 32 字节 hex）", text: $manualKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("广播名（与 SN 不同时才需要填）", text: $manualName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack(spacing: 10) {
                        Button {
                            saveCredentials(connect: false)
                        } label: {
                            Label("只保存", systemImage: "tray.and.arrow.down")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)

                        if controller.bleCredentials != nil {
                            Button {
                                if let key = controller.bleCredentials?.bleKeyHex {
                                    revealKey.toggle()
                                    manualKey = revealKey ? key : ""
                                }
                            } label: {
                                Text(revealKey ? "隐藏密钥" : "查看密钥")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)

                            Button(role: .destructive) {
                                controller.clearBLECredentials()
                                manualSN = ""; manualKey = ""; manualName = ""
                            } label: {
                                Text("清除")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 13)
            }
        }
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func saveCredentials(connect: Bool) {
        let credentials = NinebotBLECredentials(
            sn: manualSN,
            bleKeyHex: manualKey.isEmpty ? (controller.bleCredentials?.bleKeyHex ?? "") : manualKey,
            preferredDeviceName: manualName.isEmpty ? nil : manualName
        )
        controller.saveBLECredentials(credentials)
        if connect, !controller.bleState.isConnected {
            controller.connectBLE()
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

                sparkline.frame(height: 34)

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
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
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
        if let image = controller.previewStore.image {
            Image(decorative: image, scale: 1)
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
                            ForEach(Array(controller.logs.suffix(160).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 280)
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
