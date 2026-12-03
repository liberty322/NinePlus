//
//  NinebotTelemetryView.swift
//  mini-ninebot
//
//  「记录」页：蓝牙遥测仪表。数据全部来自车辆 BLE，不依赖 GPS。
//

import SwiftUI

// MARK: - 通用卡片

struct NinebotDashCard<Content: View>: View {
    let title: String
    let systemImage: String
    var accessory: AnyView?
    @ViewBuilder var content: Content

    init(
        title: String,
        systemImage: String,
        accessory: AnyView? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if let accessory {
                    accessory
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

// MARK: - 主页面

struct NinebotTelemetryView: View {
    @StateObject private var engine = NinebotDashEngine()

    @State private var showPairing = false
    @State private var revealKey = false
    @State private var showLogs = false
    @State private var showCarPlay = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                connectionCard
                if engine.isConnected || !engine.speedHistory.isEmpty {
                    telemetryCard
                    instrumentCard
                }
                credentialCard
                logCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("遥测")
        .navigationBarTitleDisplayMode(.inline)
        .scrollIndicators(.hidden)
        .sheet(isPresented: $showPairing) {
            NinebotPairingSheet { sn, key, name in
                engine.applyPairedCredential(sn: sn, key: key, name: name)
            }
        }
        .onChange(of: engine.castOutput) { _, newValue in
            showCarPlay = (newValue == .carPlay)
        }
        .fullScreenCover(isPresented: $showCarPlay, onDismiss: { engine.endCarPlay() }) {
            NinebotCarPlayHost { showCarPlay = false }
                .ignoresSafeArea()
        }
    }

    // MARK: 连接

    private var connectionCard: some View {
        NinebotDashCard(
            title: "车辆连接",
            systemImage: "antenna.radiowaves.left.and.right",
            accessory: AnyView(statusChip)
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "car.side.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(engine.isConnected ? themeAccent : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(engine.sn.isEmpty ? "未绑定车辆" : engine.sn)
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                        Text(engine.adapterLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                if engine.isConnected {
                    HStack(spacing: 8) {
                        Button(role: .destructive) {
                            engine.disconnect()
                        } label: {
                            Label("断开", systemImage: "xmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            showPairing = true
                        } label: {
                            Label("重新配对", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .font(.system(size: 13, weight: .medium))
                } else {
                    Button {
                        engine.connect()
                    } label: {
                        Label("连接车辆", systemImage: "bolt.horizontal.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(themeAccent)
                    .disabled(!engine.isConfigured)
                    .font(.system(size: 14, weight: .semibold))
                }

                Text(engine.statusLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
    }

    private var statusChip: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(engine.isConnected ? themeAccent : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(engine.isConnected ? "已连接" : "未连接")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(engine.isConnected ? themeAccent : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule().fill(
                (engine.isConnected ? themeAccent : Color.secondary).opacity(0.12)
            )
        )
    }

    // MARK: 遥测

    private var telemetryCard: some View {
        NinebotDashCard(title: "实时遥测", systemImage: "gauge.with.dots.needle.67percent") {
            VStack(spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(engine.speedText)
                        .font(.system(size: 56, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text("km/h")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(engine.powerText)
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("实时功率")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }

                sparkline
                    .frame(height: 34)

                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                    spacing: 10
                ) {
                    metric("电量", engine.batteryText, "battery.75")
                    metric("电压", engine.voltageText, "bolt.fill")
                    metric("续航", engine.rangeText, "point.topleft.down.to.point.bottomright.curvepath")
                    metric("本程", engine.tripText, "road.lanes")
                    metric("峰值", String(format: "%.0f W", engine.peakPowerWatts), "chart.line.uptrend.xyaxis")
                    metric("刷新", String(format: "%.0f Hz", engine.speedPollHz), "waveform.path.ecg")
                }
            }
        }
    }

    private func metric(_ title: String, _ value: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private var sparkline: some View {
        GeometryReader { geo in
            let values = engine.speedHistory
            let maxValue = max(values.max() ?? 1, 1)
            let stepX = values.count > 1 ? geo.size.width / CGFloat(values.count - 1) : geo.size.width

            Path { path in
                for (index, value) in values.enumerated() {
                    let x = CGFloat(index) * stepX
                    let y = geo.size.height * (1 - CGFloat(value / maxValue))
                    if index == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(themeAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }

    // MARK: 仪表与投屏

    private var instrumentCard: some View {
        NinebotDashCard(title: "仪表与投屏", systemImage: "rectangle.on.rectangle") {
            VStack(alignment: .leading, spacing: 14) {
                preview

                VStack(alignment: .leading, spacing: 6) {
                    Text("主题")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(DashboardTheme.allCases) { item in
                                themeChip(item)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .scrollIndicators(.hidden)
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("车机屏幕")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Picker("", selection: $engine.screenModel) {
                            ForEach(NinebotDashboardModel.allCases) { model in
                                Text(model.shortBadge).tag(model)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("投屏方式")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    HStack(spacing: 8) {
                        ForEach(NinebotCastOutput.allCases) { output in
                            castButton(output)
                        }
                    }
                }

                if engine.castOutput == .instrument {
                    HStack(spacing: 6) {
                        TextField("车机 IP", text: $engine.targetIP)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                    }
                    HStack(spacing: 12) {
                        Text(String(format: "%.0f fps", engine.streamStats.currentFps))
                        Text(String(format: "%.0f kbps", engine.streamStats.currentKbps))
                        Text("\(engine.streamStats.framesSent) 帧")
                        Spacer()
                        Text(engine.streamStats.statusText)
                            .lineLimit(1)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black)
            if let image = engine.previewImage {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "speedometer")
                        .font(.system(size: 22))
                    Text("连接后显示仪表预览")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.white.opacity(0.35))
            }
        }
        .aspectRatio(CGFloat(engine.screenModel.width) / CGFloat(engine.screenModel.height), contentMode: .fit)
    }

    private func themeChip(_ item: DashboardTheme) -> some View {
        let selected = engine.theme == item
        return Button {
            engine.theme = item
        } label: {
            Text(item.displayName)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(
                        selected ? themeAccent.opacity(0.16) : Color.primary.opacity(0.05)
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        selected ? themeAccent.opacity(0.6) : Color.clear,
                        lineWidth: 1
                    )
                )
                .foregroundStyle(selected ? themeAccent : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func castButton(_ output: NinebotCastOutput) -> some View {
        let selected = engine.castOutput == output
        return Button {
            engine.setCastOutput(output)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: output.systemImage)
                    .font(.system(size: 15))
                Text(output.title)
                    .font(.system(size: 11, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(selected ? themeAccent.opacity(0.14) : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(selected ? themeAccent.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .foregroundStyle(selected ? themeAccent : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: 凭证

    private var credentialCard: some View {
        NinebotDashCard(
            title: "蓝牙凭证",
            systemImage: "key.horizontal",
            accessory: AnyView(
                Button {
                    showPairing = true
                } label: {
                    Label("配对获取", systemImage: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(themeAccent)
            )
        ) {
            VStack(alignment: .leading, spacing: 10) {
                labeledField("车辆 SN", text: $engine.sn, placeholder: "14 位车架号")
                labeledField("BLE 广播名", text: $engine.deviceName, placeholder: "留空则使用 SN")

                VStack(alignment: .leading, spacing: 4) {
                    Text("密钥")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    HStack(spacing: 8) {
                        Group {
                            if revealKey {
                                TextField("16 或 32 字节 hex", text: $engine.keyHex)
                            } else {
                                SecureField("16 或 32 字节 hex", text: $engine.keyHex)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                        Button {
                            revealKey.toggle()
                        } label: {
                            Image(systemName: revealKey ? "eye.slash" : "eye")
                                .font(.system(size: 14))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }

                Text("凭证来源：手动粘贴，或用「配对获取」扫描车辆并通过 0x5C 写入本机密钥。配对会覆盖车机原有密码，官方九号出行 App 需重新配对。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func labeledField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.characters)
        }
    }

    // MARK: 日志

    private var logCard: some View {
        NinebotDashCard(
            title: "运行日志",
            systemImage: "text.alignleft",
            accessory: AnyView(
                Button(showLogs ? "收起" : "展开") {
                    withAnimation(.easeInOut(duration: 0.2)) { showLogs.toggle() }
                }
                .font(.system(size: 11, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(themeAccent)
            )
        ) {
            if showLogs {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(engine.logs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(height: 180)

                    Button(role: .destructive) {
                        engine.clearLogs()
                    } label: {
                        Text("清空日志").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(engine.logs.last ?? "暂无日志")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: 主题色

    private var themeAccent: Color {
        Color(red: 0.13, green: 0.82, blue: 0.28)
    }
}
