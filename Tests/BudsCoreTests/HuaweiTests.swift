import XCTest
@testable import BudsCore

final class HuaweiTests: XCTestCase {
    private func hex(_ value: String) -> [UInt8] {
        value.split(separator: " ").map { UInt8($0, radix: 16)! }
    }
    private var noiseFrame: [UInt8] { hex("5a 00 07 00 2b 2a 01 02 02 01 63 72") }
    private var batteryFrame: [UInt8] { hex("5a 00 1b 00 01 08 01 01 5d 02 03 5d 60 5f 03 03 00 00 00 04 02 14 0a 05 02 00 00 06 01 0a 14 26") }

    func testCapturedFramesAtEverySplitAndCombinedPackets() {
        XCTAssertEqual(huaweiCRC16(Array("123456789".utf8)), 0x31c3)
        for split in 0...noiseFrame.count {
            var decoder = HuaweiDecoder()
            let packets = decoder.feed(Array(noiseFrame.prefix(split))) + decoder.feed(Array(noiseFrame.dropFirst(split)) + batteryFrame)
            XCTAssertEqual(packets.count, 2)
            XCTAssertEqual(packets.first?.fields, [1: [2, 1]])
            XCTAssertEqual(packets.last?.fields[2], [93, 96, 95])
        }
        XCTAssertEqual(HuaweiFeature.wind.query.encoded(), hex("5a 00 08 00 2b b4 01 01 1d 02 00 59 4b"))
    }
    func testRejectsCorruptionDuplicateAndTruncatedFieldsAndResynchronizes() {
        var bad = noiseFrame; bad[8] ^= 1
        var decoder = HuaweiDecoder()
        XCTAssertEqual(decoder.feed([0, 1] + bad + noiseFrame), [HuaweiPacket(0x2b2a, [1: [2, 1]])])
        func framed(_ payload: [UInt8]) -> [UInt8] {
            let bytes: [UInt8] = [0x5a, 0, UInt8(payload.count + 1), 0] + payload
            let crc = huaweiCRC16(bytes)
            return bytes + [UInt8(crc >> 8), UInt8(crc & 255)]
        }
        XCTAssertTrue(decoder.feed(framed([0x2b, 0x2a, 1, 8, 0])).isEmpty)
        XCTAssertTrue(decoder.feed(framed([0x2b, 0x2a, 1, 1, 0, 1, 1, 1])).isEmpty)
        XCTAssertTrue(decoder.feed(framed([0x2b, 0x2a, 1])).isEmpty)
        XCTAssertEqual(decoder.feed(noiseFrame).count, 1)
    }
    func testResponseMatchingRejectsWriteAcknowledgments() {
        XCTAssertFalse(HuaweiFeature.latency.accepts(HuaweiPacket(0x2b6c, [1: [0]])))
        XCTAssertFalse(HuaweiFeature.wind.accepts(HuaweiPacket(0x2bb4, [1: [0x1d], 2: []])))
        XCTAssertFalse(HuaweiFeature.battery.accepts(HuaweiPacket(0x0108, [1: [0]])))
        XCTAssertFalse(HuaweiFeature.anc.accepts(HuaweiPacket(0x2b2a, [1: [1]])))
        XCTAssertTrue(HuaweiFeature.latency.accepts(HuaweiPacket(0x2b6c, [2: [0]])))
        XCTAssertTrue(HuaweiFeature.wind.accepts(HuaweiPacket(0x2bb4, [1: [0x1d], 2: [1]])))
    }
    func testHuaweiBatterySentinelsAndIndependentChargingFlags() {
        XCTAssertNil(Battery(percent: 255, charging: false))
        XCTAssertNil(Battery(percent: 128, charging: true))
        XCTAssertEqual(Battery(percent: 95, charging: true)?.percent, 95)
        XCTAssertEqual(Battery(percent: 95, charging: true)?.charging, true)
    }
    func testSettingsRespectCapabilitiesAndKeepXiaomiValuesSeparate() throws {
        var settings = HuaweiSettings()
        settings.packets[.anc] = HuaweiPacket(0x2b2a, [1: [2, 1]])
        settings.packets[.doubleTap] = HuaweiPacket(0x0120, [1: [1], 2: [1], 3: [0, 1, 2, 7], 4: [0]])
        settings.packets[.tripleTap] = HuaweiPacket(0x0126, [1: [2], 2: [2], 3: [2, 7, 255]])
        settings.packets[.noiseCycle] = HuaweiPacket(0x2b19, [1: [2], 2: [2], 3: Array(1...10)])
        XCTAssertEqual(settings.noise, NoiseSetting(mode: .anc, strength: 2))
        XCTAssertFalse(settings.options(.doubleTap).contains(where: { $0.id == 255 }))
        XCTAssertEqual(settings.options(.tripleTap).map(\.id).sorted(), [2, 7, 255])
        XCTAssertThrowsError(try settings.change(.doubleTap, side: 1, value: 255))
        XCTAssertEqual(try settings.change(.tripleTap, side: 2, value: 7).fields, [2: [7]])
        XCTAssertEqual(try settings.change(.doubleTap, side: 4, value: 255).fields, [4: [255]])
        XCTAssertEqual(try settings.change(.noiseCycle, side: 1, value: 3).fields, [1: [3]])
        XCTAssertThrowsError(try settings.change(.noiseCycle, side: 2, value: 3))
        XCTAssertThrowsError(try settings.change(.tripleTap, side: 4, value: 0))
        XCTAssertEqual(EarbudModel.matching("HUAWEI FreeBuds SE 4 ANC"), .huaweiFreeBudsSE4ANC)
        XCTAssertEqual(EarbudModel.matching("REDMI Buds 8 Pro"), .redmiBuds8Pro)
        XCTAssertNil(EarbudModel.matching("HUAWEI FreeBuds Pro 4"))
        XCTAssertNotEqual(EarbudModel.redmiBuds8Pro.serviceUUID, EarbudModel.huaweiFreeBudsSE4ANC.serviceUUID)
    }
    func testCustomEQValidatesAndPreservesSavedPresets() throws {
        var settings = HuaweiSettings()
        let gains = [-60, -50, -40, -30, -20, 0, 10, 20, 30, 60]
        let record = [UInt8(100), 10] + gains.map { UInt8(bitPattern: Int8($0)) } + Array("Custom".utf8) + Array(repeating: UInt8(0), count: 18)
        settings.packets[.eq] = HuaweiPacket(0x2b4a, [2: [100], 3: [1, 2, 3, 9], 4: [1], 8: record])
        XCTAssertTrue(settings.supportsCustomEQ)
        XCTAssertEqual(settings.customGains, gains)
        let select = try settings.change(.eq, side: 1, value: 100)
        XCTAssertEqual(select.fields[3], gains.map { UInt8(bitPattern: Int8($0)) })
        XCTAssertEqual(select.fields[5], [1])
        XCTAssertThrowsError(try settings.customEQPacket(id: 99, name: "Test", gains: gains))
        XCTAssertThrowsError(try settings.customEQPacket(id: 100, name: "", gains: gains))
        XCTAssertThrowsError(try settings.customEQPacket(id: 100, name: "Test", gains: [61] + Array(repeating: 0, count: 9)))
        settings.packets[.eq] = HuaweiPacket(0x2b4a, [2: [100], 4: [1], 8: record + [0]])
        XCTAssertNil(settings.customPresets)
        XCTAssertFalse(settings.supportsCustomEQ)
    }
}
