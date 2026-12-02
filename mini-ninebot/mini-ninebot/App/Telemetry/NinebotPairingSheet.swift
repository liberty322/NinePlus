//
//  NinebotPairingSheet.swift
//  mini-ninebot
//
//  凭证配对面板：直接复用 NBKey 移植过来的 NinebotSession
//  （0x5B PRE_COMM -> 0x5C SET_PWD -> 0x5D AUTH）。
//

import SwiftUI

struct NinebotPairingSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// 配对成功后回调 (sn, keyHex, bleName)
    let onPaired: (String, String, String) -> Void

    @StateObject private var session = NinebotSession()
    @State private var existingKey = ""
    @State private var showExistingField = false

    var body: some View {
        NavigationStack {
            List {
                statusSection
                deviceSection
                actionSection
                logSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("配对获取凭证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                session.startScan()
            }
            .onDisappear {
                session.stopScan()
            }
            .onChange(of: session.credential?.pwdHex) { _, newValue in
                guard newValue != nil, let credential = session.credential else { return }
                onPaired(credential.sn, credential.pwdHex, credential.btName)
                dismiss()
            }
        }
    }

    // MARK: 状态

    private var statusSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(phaseColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.status)
                        .font(.system(size: 13, weight: .medium))
                    Text("阶段：\(session.phase.rawValue)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if session.readyForButtonPress {
                Label {
                    Text("车机已进入配对确认态，请在车上按 P 键")
                        .font(.system(size: 12))
                } icon: {
                    Image(systemName: "button.programmable")
                }
                .foregroundStyle(.orange)
            }

            if !session.authParamHex.isEmpty {
                HStack {
                    Text("authParam")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(session.authParamHex)
                        .font(.system(size: 10, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if let credential = session.credential {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已取得凭证")
                        .font(.system(size: 11, weight: .semibold))
                    Text(credential.sn)
                        .font(.system(size: 12, design: .monospaced))
                    Text(credential.pwdHex)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private var phaseColor: Color {
        switch session.phase {
        case .done: return .green
        case .failed: return .red
        case .idle: return .gray
        default: return .orange
        }
    }

    // MARK: 设备列表

    private var deviceSection: some View {
        Section {
            if session.sortedDevices.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.scanning ? "正在扫描车辆…" : "未发现车辆")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(session.sortedDevices) { item in
                    Button {
                        session.connect(item)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayName)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                HStack(spacing: 8) {
                                    Text(item.versionBadge)
                                    if let advLen = item.advSNLength {
                                        Text("SN \(advLen)")
                                    }
                                    Text("型号 \(item.modelText)")
                                }
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            signalBars(item.bars)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                session.scanning ? session.stopScan() : session.startScan()
            } label: {
                Label(session.scanning ? "停止扫描" : "重新扫描", systemImage: "arrow.clockwise")
                    .font(.system(size: 12))
            }
        } header: {
            Text("附近车辆（按信号强度排序）")
        }
    }

    private func signalBars(_ bars: Int) -> some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { index in
                Capsule()
                    .fill(index < bars ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 3, height: CGFloat(5 + index * 3))
            }
        }
    }

    // MARK: 操作

    private var actionSection: some View {
        Section {
            Button {
                session.beginPairing(forceNew: true)
            } label: {
                Label("建立本机配对（写入新密钥）", systemImage: "key.fill")
                    .font(.system(size: 13, weight: .medium))
            }
            .disabled(!canAct)

            if showExistingField {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("已有密钥（16/32 字节 hex）", text: $existingKey)
                        .font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        session.authenticateExisting(pwdHex: existingKey)
                    } label: {
                        Text("验证密钥").font(.system(size: 12, weight: .medium))
                    }
                    .disabled(existingKey.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else {
                Button {
                    showExistingField = true
                } label: {
                    Label("用已有密钥验证", systemImage: "checkmark.shield")
                        .font(.system(size: 13))
                }
            }

            if session.phase != .idle {
                Button(role: .destructive) {
                    session.disconnect()
                } label: {
                    Label("断开", systemImage: "xmark.circle")
                        .font(.system(size: 13))
                }
            }
        } header: {
            Text("操作")
        } footer: {
            Text("「建立本机配对」会向车机写入一条新密码（0x5C）。写入后官方九号出行 App 的原有配对失效，需要用同一条密钥重新配对。")
                .font(.system(size: 10))
        }
    }

    private var canAct: Bool {
        switch session.phase {
        case .preparing, .needsPairing, .pairing, .authenticating:
            return true
        default:
            return false
        }
    }

    // MARK: 日志

    private var logSection: some View {
        Section {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(session.log.suffix(80).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(height: 160)
        } header: {
            Text("会话日志")
        }
    }
}
