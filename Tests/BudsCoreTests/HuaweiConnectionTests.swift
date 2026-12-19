import XCTest
import IOBluetooth
@testable import BudsCore

private final class HuaweiTestChannel: IOBluetoothRFCOMMChannel {
    weak var controller: BudsController?
    var open = true
    var writes: [HuaweiPacket] = []
    var modelCode = "BTFT0026"
    var gestures: [UInt8: [UInt8]] = [1: [1], 2: [1], 3: [0, 1, 2, 7], 4: [0], 5: [0]]
    override func isOpen() -> Bool { open }
    override func close() -> IOReturn { open = false; return kIOReturnSuccess }
    override func setDelegate(_ delegate: Any!) -> IOReturn { controller = delegate as? BudsController; return kIOReturnSuccess }
    override func getMTU() -> BluetoothRFCOMMMTU { 990 }
    override func writeAsync(_ data: UnsafeMutableRawPointer!, length: UInt16, refcon: UnsafeMutableRawPointer!) -> IOReturn {
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: Int(length)))
        var decoder = HuaweiDecoder()
        guard let packet = decoder.feed(bytes).first else { XCTFail("Huawei received another model's frame"); return kIOReturnError }
        writes.append(packet)
        let response: HuaweiPacket?
        switch packet.command {
        case 0x0107: response = HuaweiPacket(0x0107, [7: Array("1.9.0.199".utf8), 15: Array(modelCode.utf8)])
        case 0x0108: response = HuaweiPacket(0x0108, [2: [93, 96, 255], 3: [1, 0, 0]])
        case 0x2b2a: response = HuaweiPacket(0x2b2a, [1: [2, 1]])
        case 0x0120: response = HuaweiPacket(0x0120, gestures)
        case 0x011f:
            for (key, value) in packet.fields { gestures[key] = value }
            if let call = packet.fields[4] { gestures[5] = call }
            response = HuaweiPacket(0x011f, [3: [0]]) // A write ACK alone cannot complete the edit.
        default: response = nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let controller = self.controller else { return }
            controller.rfcommChannelWriteComplete(self, refcon: nil, status: kIOReturnSuccess)
            if var bytes = response?.encoded() {
                let count = bytes.count
                bytes.withUnsafeMutableBytes { controller.rfcommChannelData(self, data: $0.baseAddress, length: count) }
            }
        }
        return kIOReturnSuccess
    }
}
private final class HuaweiTestService: IOBluetoothSDPServiceRecord {
    override func getRFCOMMChannelID(_ channelID: UnsafeMutablePointer<BluetoothRFCOMMChannelID>!) -> IOReturn {
        channelID.pointee = 1; return kIOReturnSuccess
    }
}
private final class HuaweiTestDevice: IOBluetoothDevice {
    let testChannel = HuaweiTestChannel()
    let service = HuaweiTestService()
    override var name: String! { "HUAWEI FreeBuds SE 4 ANC" }
    override func isConnected() -> Bool { true }
    override func performSDPQuery(_ target: Any!) -> IOReturn { kIOReturnSuccess }
    override func getServiceRecord(for uuid: IOBluetoothSDPUUID!) -> IOBluetoothSDPServiceRecord! { service }
    override func openRFCOMMChannelAsync(_ channel: AutoreleasingUnsafeMutablePointer<IOBluetoothRFCOMMChannel?>!, withChannelID channelID: BluetoothRFCOMMChannelID, delegate: Any!) -> IOReturn {
        XCTAssertEqual(channelID, 1)
        testChannel.controller = delegate as? BudsController
        channel.pointee = testChannel; return kIOReturnSuccess
    }
}

final class HuaweiConnectionTests: XCTestCase {
    private func open(_ device: HuaweiTestDevice) -> BudsController {
        let controller = BudsController(pairedDevices: { [device] })
        controller.start()
        controller.sdpQueryComplete(device, status: kIOReturnSuccess)
        controller.rfcommChannelOpenComplete(device.testChannel, status: kIOReturnSuccess)
        return controller
    }
    private func wait(_ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !predicate(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(predicate())
    }
    func testHardwareIdentityGatesWritesAndHuaweiCannotEnterXiaomiFirmwareFlow() {
        let device = HuaweiTestDevice(); device.testChannel.modelCode = "NOT-SE4"
        let controller = open(device)
        defer { controller.stop() }
        wait { controller.lastError != nil }
        XCTAssertNil(controller.noise)
        var completed = false
        Task { @MainActor in
            do { try await controller.editHuaweiSetting(.doubleTap, side: 1, value: 7); XCTFail("Unverified device accepted a write") } catch {}
            do { try await controller.checkFirmwareVersions(); XCTFail("Huawei entered Xiaomi firmware flow") } catch {}
            completed = true
        }
        wait { completed }
        XCTAssertTrue(device.testChannel.writes.allSatisfy { $0.command == 0x0107 })
    }
    func testVerifiedHuaweiReadsAndSingleSideWriteWithIndependentReadback() {
        let device = HuaweiTestDevice()
        let controller = open(device)
        defer { controller.stop() }
        wait { controller.noise != nil }
        XCTAssertEqual(controller.model, .huaweiFreeBudsSE4ANC)
        XCTAssertEqual(controller.left?.charging, true)
        XCTAssertEqual(controller.right?.percent, 96)
        XCTAssertNil(controller.caseBattery)
        var completed = false
        Task { @MainActor in
            do { try await controller.editHuaweiSetting(.doubleTap, side: 2, value: 7) }
            catch { XCTFail(error.localizedDescription) }
            completed = true
        }
        wait { completed }
        let packets = device.testChannel.writes
        XCTAssertEqual(packets.filter { $0.command == 0x011f }, [HuaweiPacket(0x011f, [2: [7]])])
        XCTAssertEqual(packets.suffix(3).map(\.command), [0x0120, 0x011f, 0x0120])
        XCTAssertEqual(controller.huaweiSettings.value(.doubleTap, side: 1), 1)
        XCTAssertEqual(controller.huaweiSettings.value(.doubleTap, side: 2), 7)
        controller.stop()
        XCTAssertNil(controller.noise)
        XCTAssertTrue(controller.huaweiSettings.packets.isEmpty)
    }
    func testCallControlMirrorChangesWithoutChangingMediaAssignments() {
        let device = HuaweiTestDevice()
        let controller = open(device)
        defer { controller.stop() }
        wait { controller.noise != nil }
        var completed = false
        Task { @MainActor in
            do { try await controller.editHuaweiSetting(.doubleTap, side: 4, value: 255) }
            catch { XCTFail(error.localizedDescription) }
            completed = true
        }
        wait { completed }
        XCTAssertEqual(controller.huaweiSettings.value(.doubleTap, side: 4), 255)
        XCTAssertEqual(controller.huaweiSettings.value(.doubleTap, side: 5), 255)
        XCTAssertEqual(controller.huaweiSettings.value(.doubleTap, side: 1), 1)
        XCTAssertEqual(controller.huaweiSettings.value(.doubleTap, side: 2), 1)
    }
}
