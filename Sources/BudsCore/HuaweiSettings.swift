import Foundation

public enum EarbudModel: String, CaseIterable {
    case redmiBuds8Pro, huaweiFreeBudsSE4ANC
    public var title: String { self == .redmiBuds8Pro ? "REDMI Buds 8 Pro" : "HUAWEI FreeBuds SE 4 ANC" }
    public static func matching(_ name: String) -> Self? {
        allCases.first { name.localizedCaseInsensitiveContains($0.title) }
    }
    public var serviceUUID: [UInt8] {
        self == .redmiBuds8Pro
            ? [0,0,0xfd,0x2d,0,0,0x10,0,0x80,0,0,0x80,0x5f,0x9b,0x34,0xfb]
            : [0,0,0x11,0x01,0,0,0x10,0,0x80,0,0,0x80,0x5f,0x9b,0x34,0xfb]
    }
}

public struct HuaweiOption: Identifiable, Equatable {
    public let id: UInt8
    public let title: String
    public init(_ id: UInt8, _ title: String) { self.id = id; self.title = title }
}

/// SE 4 ANC values differ from Xiaomi, including the order of noise read/write bytes.
public struct HuaweiSettings: Equatable {
    public var packets: [HuaweiFeature: HuaweiPacket] = [:]
    public init() {}
    public static let ancLevels = [HuaweiOption(1, "Comfort"), HuaweiOption(0, "Balanced"), HuaweiOption(2, "Ultra"), HuaweiOption(3, "Dynamic")]
    public var noise: NoiseSetting? {
        guard let value = packets[.anc]?.fields[1], value.count == 2,
              let mode = NoiseMode(rawValue: value[1]) else { return nil }
        return NoiseSetting(mode: mode, strength: value[0])
    }
    public func value(_ feature: HuaweiFeature, side: UInt8) -> UInt8? {
        packets[feature]?.byte(side).map(UInt8.init)
    }
    public var equalizerPreset: UInt8? { value(.eq, side: 2) }
    public var lowLatency: Bool? { value(.latency, side: 2).flatMap { $0 <= 1 ? $0 == 1 : nil } }
    public var windReduction: Bool? { value(.wind, side: 2).flatMap { $0 <= 1 ? $0 == 1 : nil } }
    public var callGestures: Bool? { value(.doubleTap, side: 4).flatMap { $0 == 0 ? true : $0 == 255 ? false : nil } }
    public var customGains: [Int]? {
        if let current = customPresets?.first(where: { $0.id == equalizerPreset }) { return current.gains }
        guard let bytes = packets[.eq]?.fields[6], bytes.count == 10 else { return nil }
        let gains = bytes.map { Int(Int8(bitPattern: $0)) }
        return gains.allSatisfy { (-60...60).contains($0) } ? gains : nil
    }
    public var supportsCustomEQ: Bool { packets[.eq]?.fields[4] == [1] && customPresets != nil }
    public var customPresets: [HuaweiEQPreset]? {
        guard let bytes = packets[.eq]?.fields[8], bytes.count.isMultiple(of: 36) else { return nil }
        var presets: [HuaweiEQPreset] = []
        for offset in stride(from: 0, to: bytes.count, by: 36) {
            let id = bytes[offset]
            let gains = bytes[(offset + 2)..<(offset + 12)].map { Int(Int8(bitPattern: $0)) }
            guard (100...102).contains(id), bytes[offset + 1] == 10,
                  gains.allSatisfy({ (-60...60).contains($0) }), !presets.contains(where: { $0.id == id }) else { return nil }
            guard let name = String(bytes: bytes[(offset + 12)..<(offset + 36)].prefix(while: { $0 != 0 }), encoding: .utf8) else { return nil }
            presets.append(HuaweiEQPreset(id: id, name: name, gains: gains))
        }
        return presets
    }
    public func customEQPacket(id: UInt8, name: String, gains: [Int], delete: Bool = false) throws -> HuaweiPacket {
        let name = Array(name.utf8)
        guard supportsCustomEQ, (100...102).contains(id), !name.isEmpty, name.count <= 24,
              gains.count == 10, gains.allSatisfy({ (-60...60).contains($0) }) else { throw FirmwareFailure("Unsupported custom EQ data.") }
        return HuaweiPacket(0x2b49, [1: [id], 2: [10], 3: gains.map { UInt8(bitPattern: Int8($0)) }, 4: name, 5: [delete ? 2 : 1]])
    }
    public func options(_ feature: HuaweiFeature, side: UInt8 = 1) -> [HuaweiOption] {
        let known: [HuaweiOption]
        switch feature {
        case .eq: known = [.init(1, "Default"), .init(2, "Bass"), .init(3, "Treble"), .init(9, "Voices")]
        case .longTap: known = [.init(10, "Cycle noise modes"), .init(18, "Volume up"), .init(19, "Volume down"), .init(0, "Voice assistant"), .init(255, "None")]
        case .noiseCycle: known = [.init(1, "Off + noise cancelling"), .init(2, "All three modes"), .init(3, "Noise cancelling + transparency"), .init(4, "Off + transparency")]
        default: known = [.init(1, "Play / pause"), .init(2, "Next track"), .init(7, "Previous track"), .init(0, "Voice assistant"), .init(255, "None")]
        }
        let supported = packets[feature]?.fields[3] ?? []
        var result = supported.isEmpty ? known : known.filter { supported.contains($0.id) }
        if feature == .eq { result += (customPresets ?? []).map { .init($0.id, $0.name) } }
        let current = feature == .eq ? equalizerPreset : value(feature, side: side)
        if let current, !result.contains(where: { $0.id == current }) {
            result.append(.init(current, known.first { $0.id == current }?.title ?? "Device setting (\(current))"))
        }
        return result
    }
    public func change(_ feature: HuaweiFeature, side: UInt8, value: UInt8) throws -> HuaweiPacket {
        guard let command = feature.writeCommand else { throw FirmwareFailure("This setting is read-only.") }
        switch feature {
        case .doubleTap where side == 4:
            guard callGestures != nil, [0, 255].contains(value) else { throw FirmwareFailure("Call gestures unavailable.") }
        case .doubleTap, .tripleTap, .longTap, .noiseCycle:
            // SE 4 ANC reports two cycle fields, but only field 1 is writable and
            // changes both. Captured on firmware 1.9.0.199; this is a shared setting.
            if feature == .noiseCycle, side != 1 { throw FirmwareFailure("Noise cycling is shared by both Huawei earbuds.") }
            guard [1, 2].contains(side), self.value(feature, side: side) != nil,
                  options(feature, side: side).contains(where: { $0.id == value }) else { throw FirmwareFailure("Unsupported gesture assignment.") }
        case .eq:
            if let custom = customPresets?.first(where: { $0.id == value }) {
                return try customEQPacket(id: custom.id, name: custom.name, gains: custom.gains)
            }
            guard [1, 2, 3, 9].contains(value), options(.eq).contains(where: { $0.id == value }) else { throw FirmwareFailure("Unsupported EQ preset.") }
            return HuaweiPacket(command, [1: [value]])
        case .latency:
            guard lowLatency != nil, value <= 1 else { throw FirmwareFailure("Low latency unavailable.") }
            return HuaweiPacket(command, [1: [value]])
        case .wind:
            guard windReduction != nil, value <= 1 else { throw FirmwareFailure("Wind reduction unavailable.") }
            return HuaweiPacket(command, [1: [0x1d], 2: [value]])
        default: throw FirmwareFailure("Unsupported setting.")
        }
        return HuaweiPacket(command, [side: [value]])
    }
}

public struct HuaweiEQPreset: Equatable, Identifiable {
    public let id: UInt8
    public let name: String
    /// Signed tenths of a decibel, ten bands in device order.
    public let gains: [Int]
}
