import Foundation
import BudsCore

/// Explicit diagnostic command: reversible writes, independently read back and restored.
@MainActor func runHuaweiSmoke(_ controller: BudsController) async throws {
    guard controller.model == .huaweiFreeBudsSE4ANC else { throw FirmwareFailure("Connect FreeBuds SE 4 ANC for this diagnostic.") }
    try await controller.readHuaweiSettings()
    let before = controller.huaweiSettings
    func test(_ label: String, change: () async throws -> Void, restore: () async throws -> Void) async throws {
        do { try await change(); print("PASS: \(label) write and readback") }
        catch {
            let failure = error
            do { try await restore(); print("RESTORED after failure: \(label)") }
            catch { throw FirmwareFailure("\(label) failed and could not restore: \(error.localizedDescription)") }
            throw failure
        }
        try await restore()
        print("PASS: \(label) original restored")
    }
    if let noise = before.noise {
        func restore() async throws {
            // Restore the remembered ANC level before restoring a different mode.
            if noise.mode == .anc { try await controller.changeHuaweiNoise(mode: .anc, level: noise.strength) }
            else { try await controller.changeHuaweiNoise(mode: noise.mode) }
        }
        for mode in NoiseMode.allCases {
            try await test("Noise mode \(mode.title)", change: { try await controller.changeHuaweiNoise(mode: mode) }, restore: restore)
        }
        for level in noise.mode == .anc ? HuaweiSettings.ancLevels : [] {
            try await test("ANC \(level.title)", change: { try await controller.changeHuaweiNoise(mode: .anc, level: level.id) }, restore: restore)
        }
    }
    for feature in [HuaweiFeature.doubleTap, .tripleTap, .longTap, .noiseCycle] {
        for side: UInt8 in [1, 2] {
            if feature == .noiseCycle, side == 2 { continue }
            guard let original = before.value(feature, side: side),
                  let target = before.options(feature, side: side).first(where: { $0.id != original })?.id else { continue }
            try await test("\(feature.title) side \(side)", change: {
                try await controller.editHuaweiSetting(feature, side: side, value: target)
            }, restore: { try await controller.editHuaweiSetting(feature, side: side, value: original) })
        }
    }
    if let enabled = before.callGestures {
        try await test("Double-tap call controls", change: {
            try await controller.editHuaweiSetting(.doubleTap, side: 4, value: enabled ? 255 : 0)
        }, restore: { try await controller.editHuaweiSetting(.doubleTap, side: 4, value: enabled ? 0 : 255) })
    }
    if let original = before.equalizerPreset, let target = before.options(.eq).first(where: { $0.id != original })?.id {
        try await test("EQ preset", change: { try await controller.editHuaweiSetting(.eq, value: target) },
                       restore: { try await controller.editHuaweiSetting(.eq, value: original) })
    }
    for feature in [HuaweiFeature.latency, .wind] {
        if let original = before.value(feature, side: 2), original <= 1 {
            try await test(feature.rawValue, change: { try await controller.editHuaweiSetting(feature, value: original == 0 ? 1 : 0) },
                           restore: { try await controller.editHuaweiSetting(feature, value: original) })
        }
    }
    try await controller.readHuaweiSettings()
    for feature in [HuaweiFeature.anc, .doubleTap, .tripleTap, .longTap, .noiseCycle, .eq, .latency, .wind] {
        guard before.packets[feature] == controller.huaweiSettings.packets[feature] else { throw FirmwareFailure("Final settings differ for \(feature.title).") }
    }
    print("PASS: all settings match initial snapshot; control connection retained")
}

@MainActor func runHuaweiEQSmoke(_ controller: BudsController) async throws {
    guard controller.model == .huaweiFreeBudsSE4ANC else { throw FirmwareFailure("Connect FreeBuds SE 4 ANC for this diagnostic.") }
    try await controller.readHuaweiSettings()
    let before = controller.huaweiSettings
    guard before.supportsCustomEQ, let original = before.equalizerPreset,
          let id = (UInt8(100)...102).first(where: { candidate in before.customPresets?.contains(where: { $0.id == candidate }) == false }) else {
        throw FirmwareFailure("No unused custom EQ slot is available for this test.")
    }
    let name = "Buds Bar test"
    var gains = [10, -10, 0, 0, 0, 0, 0, 0, 0, 0]
    func restore() async throws {
        try await controller.readHuaweiSettings()
        if let testPreset = controller.huaweiSettings.customPresets?.first(where: { $0.id == id }) {
            try await controller.saveHuaweiEQ(id: id, name: testPreset.name, gains: testPreset.gains, delete: true)
        }
        try await controller.editHuaweiSetting(.eq, value: original)
        guard controller.huaweiSettings.packets[.eq] == before.packets[.eq] else {
            throw FirmwareFailure("EQ did not return to the initial snapshot.")
        }
        print("PASS: temporary EQ preset deleted; original EQ snapshot restored")
    }
    do {
        try await controller.saveHuaweiEQ(id: id, name: name, gains: gains)
        print("PASS: custom EQ creation and signed gains readback")
        gains[9] = 10
        try await controller.saveHuaweiEQ(id: id, name: name, gains: gains)
        print("PASS: custom EQ editing and readback")
        try await controller.editHuaweiSetting(.eq, value: original)
        try await controller.editHuaweiSetting(.eq, value: id)
        print("PASS: custom EQ reselection and readback")
    } catch {
        let failure = error
        do { try await restore() }
        catch { throw FirmwareFailure("Custom EQ failed and restoration failed: \(error.localizedDescription)") }
        throw failure
    }
    try await restore()
}
