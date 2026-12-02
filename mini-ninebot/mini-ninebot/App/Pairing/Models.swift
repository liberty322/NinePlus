import Foundation
import CoreBluetooth

// MARK: - 十六进制

enum Hex {
    static func of(_ data: Data) -> String {
        data.map { String(format: "%02X", Int($0)) }.joined()
    }

    static func byte(_ value: UInt8) -> String {
        String(format: "%02X", Int(value))
    }

    /// 宽松解析：允许空格、冒号、横线、0x 前缀；奇数长度或非法字符返回 nil
    static func data(_ text: String) -> Data? {
        var cleaned = text.uppercased()
        for junk in [" ", ":", "-", "0X", "\n", "\t"] {
            cleaned = cleaned.replacingOccurrences(of: junk, with: "")
        }
        guard !cleaned.isEmpty, cleaned.count % 2 == 0 else { return nil }
        var out = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}

// MARK: - 扫描到的设备

struct Discovered: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    /// 广播里的 local name —— key1 的唯一来源，GATT 0x2A00 不算
    let name: String
    let peripheralName: String?
    let rssi: Int
    let adv: Advertisement?
    let parseError: String?

    var displayName: String {
        if !name.isEmpty { return name }
        if let p = peripheralName, !p.isEmpty { return p }
        return "未命名"
    }

    /// v2 / v3 来自 DashX 的 Advertisement 解析结果
    var versionBadge: String { adv.map { "v\($0.protocolVersion)" } ?? "?" }

    var advSNLength: Int? { adv?.serialNumberLength }

    var modelText: String { adv?.model.map(String.init) ?? "—" }

    /// 信号 4 格：-55 / -70 / -82 / -95 分界
    var bars: Int {
        switch rssi {
        case let r where r >= -55: return 4
        case let r where r >= -70: return 3
        case let r where r >= -82: return 2
        case let r where r >= -95: return 1
        default: return 0
        }
    }
}

// MARK: - 凭证

struct Credential: Equatable {
    var sn: String
    /// 32 字节（64 hex）—— 与 DashX prepareCandidate 一致
    var pwdHex: String
    var btName: String
    var authParamHex: String
    var protocolVersion: UInt8
    var model: UInt16?
    var createdAt: Date
    var source: String

    var byteCount: Int { pwdHex.count / 2 }

    var json: String {
        let formatter = ISO8601DateFormatter()
        return """
        {
          "sn": "\(sn)",
          "password_hex": "\(pwdHex)",
          "password_bytes": \(byteCount),
          "bt_name": "\(btName)",
          "auth_param_hex": "\(authParamHex)",
          "protocol_version": \(protocolVersion),
          "model": \(model.map(String.init) ?? "null"),
          "source": "\(source)",
          "captured_at": "\(formatter.string(from: createdAt))"
        }
        """
    }
}
