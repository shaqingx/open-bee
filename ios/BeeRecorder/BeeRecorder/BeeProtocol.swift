import CoreBluetooth
import Foundation

enum BeeProtocol {
    static let serviceUUID = CBUUID(string: "03D5D5C4-A86C-11EE-9D89-8F2089A49E7E")
    static let advertisedServiceUUID = CBUUID(string: "0000D5C4-0000-1000-8000-00805F9B34FB")
    static let controlCharacteristicUUID = CBUUID(string: "05E1F93C-D8D0-5ED8-DD88-379E4C1A3E3E")
    static let audioCharacteristicUUID = CBUUID(string: "B189A505-A86C-11EE-A5FB-8F2089A49E7E")

    static let advertisedName = "Bee"
    static let legacyCompanyID: UInt16 = 0xBEEE
    static let frontierCompanyID: UInt16 = 0xBEEF

    enum DeviceState: UInt8, CustomStringConvertible {
        case mute = 0
        case recording = 1
        case sleepHWVAD = 2
        case powerOff = 3
        case sleepSWVAD = 4

        var description: String {
            switch self {
            case .mute: return "静音 (MUTE)"
            case .recording: return "录音中 (RECORDING)"
            case .sleepHWVAD: return "硬件休眠 (HW_VAD)"
            case .powerOff: return "已关机 (POWER_OFF)"
            case .sleepSWVAD: return "软件休眠 (SW_VAD)"
            }
        }
    }

    enum CodecType: UInt8, CustomStringConvertible {
        case opus = 0
        case aac = 1
        case unknown = 255

        var description: String {
            switch self {
            case .opus: return "OPUS"
            case .aac: return "AAC"
            case .unknown: return "UNKNOWN"
            }
        }
    }

    enum Cmd: UInt16 {
        case getFirmwareVersion = 0xC005
        case setDeviceState = 0xC006
        case setBitrate = 0xC008
        case getBitrate = 0xC009
        case getDeviceState = 0xC00A
        case getDeviceID = 0xC00E
        case getBatteryAndChargeState = 0xC00F
        case setBrightness = 0xC016
        case getBrightness = 0xC017
        case setEncryptionKey = 0xC018
        case getSessionNonce = 0xC019
        case getSecureIDs = 0xC01B
    }

    enum RespCode: UInt16 {
        case ok = 0x8000
        case error = 0x8001
        case invalidParam = 0x8002
        case unknownMessage = 0x8003
        case setEncryptionKeyResponse = 0x8004
        case eventButtonDoublePress = 0xA001
        case eventButtonHold = 0xA002
        case eventDeviceState = 0xA003
        case eventBatteryLevel = 0xA004
        case eventCharging = 0xA005
    }

    struct Notification {
        let code: UInt16
        let echoedCommand: UInt16?
        let payload: Data

        var knownCode: RespCode? {
            RespCode(rawValue: code)
        }
    }

    struct BatteryReading {
        let percentage: Int
        let millivolts: Int?
        let isCharging: Bool?
        let rawHex: String
    }

    static func encode(command: Cmd, payload: Data = Data()) -> Data {
        var data = Data(capacity: 2 + payload.count)
        var le = command.rawValue.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    static func reqSetEncryptionKey(_ token: Data) -> Data {
        encode(command: .setEncryptionKey, payload: token)
    }

    static func reqGetSessionNonce() -> Data {
        encode(command: .getSessionNonce)
    }

    static func reqGetDeviceState() -> Data {
        encode(command: .getDeviceState)
    }

    static func reqSetDeviceState(_ state: DeviceState) -> Data {
        encode(command: .setDeviceState, payload: Data([state.rawValue]))
    }

    static func reqGetDeviceID() -> Data {
        encode(command: .getDeviceID)
    }

    static func reqGetFirmwareVersion() -> Data {
        encode(command: .getFirmwareVersion)
    }

    static func reqGetBatteryAndChargeState() -> Data {
        encode(command: .getBatteryAndChargeState)
    }

    static func reqGetBrightness() -> Data {
        encode(command: .getBrightness, payload: Data([1]))
    }

    static func reqSetBrightness(_ brightness: Int) -> Data {
        let clamped = UInt8(min(max(brightness, 0), 100))
        return encode(command: .setBrightness, payload: Data([1, clamped]))
    }

    static func decodeBrightness(_ payload: Data) -> Int? {
        guard let first = payload.first else { return nil }
        return Int(first)
    }

    static func reqGetBitrate() -> Data {
        encode(command: .getBitrate)
    }

    static func reqSetBitrate(_ bps: Int) -> Data {
        var le = Int32(min(max(bps, 4000), 64000)).littleEndian
        let payload = withUnsafeBytes(of: &le) { Data($0) }
        return encode(command: .setBitrate, payload: payload)
    }

    static func decodeBitrate(_ payload: Data) -> Int? {
        let b = [UInt8](payload)
        guard b.count >= 4 else { return nil }
        let raw = UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
        return Int(Int32(bitPattern: raw))
    }

    static func decode(_ data: Data) -> Notification? {
        let b = [UInt8](data)
        guard b.count >= 2 else { return nil }
        let code = UInt16(b[0]) | (UInt16(b[1]) << 8)
        if code == RespCode.ok.rawValue, b.count >= 4 {
            let echoed = UInt16(b[2]) | (UInt16(b[3]) << 8)
            return Notification(code: code, echoedCommand: echoed, payload: Data(b.dropFirst(4)))
        }
        return Notification(code: code, echoedCommand: nil, payload: Data(b.dropFirst(2)))
    }

    static func decodeDeviceState(_ payload: Data) -> (DeviceState?, CodecType) {
        let b = [UInt8](payload)
        guard b.count >= 2 else { return (nil, .unknown) }
        let st = DeviceState(rawValue: b[0])
        let codec = CodecType(rawValue: b[1]) ?? .unknown
        return (st, codec)
    }

    static func decodeDeviceID(_ payload: Data) -> String? {
        let b = [UInt8](payload)
        guard b.count >= 8 else { return nil }
        let lo = UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
        let hi = UInt32(b[4]) | (UInt32(b[5]) << 8) | (UInt32(b[6]) << 16) | (UInt32(b[7]) << 24)
        return String(format: "%08X%08X", hi, lo)
    }

    /// Decodes both Frontier (3-byte LE millivolts + charge flag, or 2-byte millivolts event)
    /// and legacy (1-byte percentage + 1-byte charge flag) battery payloads.
    static func decodeBattery(_ payload: Data, includesChargingByte: Bool = true) -> BatteryReading? {
        let b = [UInt8](payload)
        guard !b.isEmpty else { return nil }
        let rawHex = payload.beeHexString

        if b.count >= 3 {
            let mv = Int(UInt16(b[0]) | (UInt16(b[1]) << 8))
            let charging = b[2] != 0
            if mv >= 2500 && mv <= 4600 {
                return BatteryReading(
                    percentage: frontierPercentage(fromMillivolts: mv),
                    millivolts: mv,
                    isCharging: charging,
                    rawHex: rawHex
                )
            }
            return BatteryReading(
                percentage: min(max(Int(b[0]), 0), 100),
                millivolts: nil,
                isCharging: b[1] != 0,
                rawHex: rawHex
            )
        }

        if b.count == 2 {
            let mv = Int(UInt16(b[0]) | (UInt16(b[1]) << 8))
            if !includesChargingByte || (mv >= 2500 && mv <= 4600) {
                if mv >= 2500 && mv <= 4600 {
                    return BatteryReading(
                        percentage: frontierPercentage(fromMillivolts: mv),
                        millivolts: mv,
                        isCharging: nil,
                        rawHex: rawHex
                    )
                }
            }
            return BatteryReading(
                percentage: min(max(Int(b[0]), 0), 100),
                millivolts: nil,
                isCharging: includesChargingByte ? (b[1] != 0) : nil,
                rawHex: rawHex
            )
        }

        return BatteryReading(
            percentage: min(max(Int(b[0]), 0), 100),
            millivolts: nil,
            isCharging: nil,
            rawHex: rawHex
        )
    }

    /// Piecewise-linear single-cell 4.35V/4.37V LiHV discharge curve calibrated against real
    /// Bee Frontier Rev D full-charge termination (EOC measured at 4369 mV resting).
    static func frontierPercentage(fromMillivolts mv: Int) -> Int {
        let points: [(Int, Int)] = [
            (3400, 0),
            (3550, 5),
            (3660, 10),
            (3730, 20),
            (3790, 35),
            (3860, 50),
            (3950, 65),
            (4060, 80),
            (4200, 92),
            (4350, 100),
        ]
        if mv <= points.first!.0 { return 0 }
        if mv >= points.last!.0 { return 100 }
        for i in 0..<(points.count - 1) {
            let (v0, p0) = points[i]
            let (v1, p1) = points[i + 1]
            if mv >= v0 && mv <= v1 {
                let ratio = Double(mv - v0) / Double(v1 - v0)
                return Int((Double(p0) + ratio * Double(p1 - p0)).rounded())
            }
        }
        return 50
    }

    static func looksLikeBee(name: String?, advertisementData: [String: Any]) -> (matched: Bool, bondedFlag: UInt8?) {
        var bonded: UInt8?
        if let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, mfg.count >= 2 {
            let b = [UInt8](mfg)
            let companyID = UInt16(b[0]) | (UInt16(b[1]) << 8)
            if companyID == frontierCompanyID || companyID == legacyCompanyID {
                if companyID == frontierCompanyID, b.count >= 13 {
                    bonded = b[12] & 0x01
                }
                return (true, bonded)
            }
        }
        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID],
           uuids.contains(advertisedServiceUUID) || uuids.contains(serviceUUID) {
            return (true, bonded)
        }
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        if name == advertisedName || localName == advertisedName {
            return (true, bonded)
        }
        return (false, nil)
    }
}

enum BeeSecretsError: LocalizedError {
    case invalidJSON
    case missingSealedToken
    case invalidSealedTokenFormat
    case invalidAesKey

    var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return "不是合法的 JSON 格式，请检查粘贴或选择的文件内容。"
        case .missingSealedToken:
            return "缺少 sealed_token_hex 字段。"
        case .invalidSealedTokenFormat:
            return "sealed_token_hex 格式异常（应为以 534b5631 ('SKV1') 开头的 108 字节十六进制字符串）。"
        case .invalidAesKey:
            return "aes_ctr_key_hex 长度异常（应为 32 位十六进制字符串）。"
        }
    }
}

struct BeeSecrets: Codable {
    let deviceIDHex: String
    let sealedTokenHex: String
    let aesCtrKeyHex: String

    enum CodingKeys: String, CodingKey {
        case deviceIDHex = "device_id_hex"
        case sealedTokenHex = "sealed_token_hex"
        case aesCtrKeyHex = "aes_ctr_key_hex"
    }

    var sealedToken: Data? { Data(beeHexString: sealedTokenHex) }
    var aesCtrKey: Data? { Data(beeHexString: aesCtrKeyHex) }

    static var storedFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent("OpenBee", isDirectory: true)
            .appendingPathComponent("device_secrets.json")
    }

    /// Loads user-imported local secrets first, falling back to an optional bundled `device_secrets.json`.
    static func loadBestAvailable() -> BeeSecrets? {
        if let raw = try? Data(contentsOf: storedFileURL),
           let parsed = try? parseAndValidate(data: raw) {
            return parsed
        }
        return loadBundled()
    }

    static func loadBundled() -> BeeSecrets? {
        guard let url = Bundle.main.url(forResource: "device_secrets", withExtension: "json"),
              let raw = try? Data(contentsOf: url) else {
            return nil
        }
        return try? parseAndValidate(data: raw)
    }

    static func parseAndValidate(data: Data) throws -> BeeSecrets {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BeeSecretsError.invalidJSON
        }
        let rawToken = (obj["sealed_token_hex"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .lowercased() ?? ""
        guard !rawToken.isEmpty else {
            throw BeeSecretsError.missingSealedToken
        }
        guard let tokenBytes = Data(beeHexString: rawToken),
              tokenBytes.count >= 28,
              tokenBytes.prefix(4) == Data("SKV1".utf8) else {
            throw BeeSecretsError.invalidSealedTokenFormat
        }

        // Auto-derive device_id_hex and aes_ctr_key_hex from SKV1 payload if omitted
        let derivedDeviceID = BeeProtocol.decodeDeviceID(Data(tokenBytes[4..<12])) ?? ""
        let derivedKeyHex = Data(tokenBytes[12..<28]).beeHexString

        let rawKey = (obj["aes_ctr_key_hex"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        let finalKeyHex = (rawKey?.isEmpty == false) ? rawKey! : derivedKeyHex
        guard finalKeyHex.count == 32, Data(beeHexString: finalKeyHex)?.count == 16 else {
            throw BeeSecretsError.invalidAesKey
        }

        let rawDeviceID = (obj["device_id_hex"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let finalDeviceID = (rawDeviceID?.isEmpty == false) ? rawDeviceID! : derivedDeviceID

        return BeeSecrets(
            deviceIDHex: finalDeviceID,
            sealedTokenHex: rawToken,
            aesCtrKeyHex: finalKeyHex
        )
    }

    static func saveToLocalStorage(_ secrets: BeeSecrets) throws {
        let url = storedFileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(secrets)
        try encoded.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func clearLocalStorage() {
        try? FileManager.default.removeItem(at: storedFileURL)
    }
}

extension Data {
    init?(beeHexString: String) {
        let cleaned = beeHexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else { return nil }
        var bytes = Data(capacity: cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let b = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self = bytes
    }

    var beeHexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
