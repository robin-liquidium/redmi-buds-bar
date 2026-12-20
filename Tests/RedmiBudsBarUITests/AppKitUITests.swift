import AppKit
import BudsCore
import MediaCore
import XCTest
@testable import RedmiBudsBarUI

/// Fast, non-blocking headless AppKit UI integration tests (zero mouse/keyboard hijacking,
/// zero focus stealing, zero Bluetooth I/O).
@MainActor
final class AppKitUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func makeSettings() -> (AppSettings, UserDefaults, String) {
        let suite = "build.robin.redmibudsbar.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let updater = UpdateService(defaults: defaults)
        return (AppSettings(updateService: updater), defaults, suite)
    }

    func testControlsViewTransitionsAcrossDisconnectedRedmiAndHuaweiStates() throws {
        let buds = BudsController.makeForTesting()
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let media = NowPlayingController()

        let vc = ControlsViewController(
            buds: buds,
            settings: settings,
            media: media,
            checkForUpdates: {},
            showEarbudSettings: {},
            showFirmware: {},
            quit: {}
        )
        let host = HeadlessWindowHost(viewController: vc, size: NSSize(width: 352, height: 240))
        defer { host.close() }

        // 1. Disconnected state shows recovery buttons and hides connected battery/noise section.
        buds.applyMockStateForTesting(
            model: .redmiBuds8Pro,
            connected: false,
            status: "Not connected"
        )
        host.fitToFittingSize(width: 352)
        host.assertLayoutInvariants()
        let reconnectButton = try XCTUnwrap(host.findButton(title: "Reconnect"))
        XCTAssertFalse(reconnectButton.isHidden)
        XCTAssertNotNil(host.findButton(title: "Open Bluetooth settings"))
        try host.renderOffscreenSnapshot(named: "redmi-controls-disconnected-light")

        // 2. Connected Redmi Buds 8 Pro state renders battery cards, noise tiles, and strength slider.
        buds.applyMockStateForTesting(
            model: .redmiBuds8Pro,
            availableModels: [.redmiBuds8Pro, .huaweiFreeBudsSE4ANC],
            connected: true,
            status: "Connected",
            noise: NoiseSetting(mode: .anc, strength: 14),
            left: Battery(percent: 90, charging: false),
            right: Battery(percent: 85, charging: false),
            caseBattery: Battery(percent: 60, charging: true),
            firmware: "2.3.4"
        )
        host.fitToFittingSize(width: 352)
        host.assertLayoutInvariants()
        XCTAssertNotNil(host.findLabel(containing: "90%"))
        XCTAssertNotNil(host.findLabel(containing: "85%"))
        XCTAssertNotNil(host.findLabel(containing: "Level 15 of 20"))
        try host.renderOffscreenSnapshot(named: "redmi-controls-connected-light")

        host.setAppearance(.darkAqua)
        try host.renderOffscreenSnapshot(named: "redmi-controls-connected-dark")

        // 3. Connected Huawei FreeBuds SE 4 ANC state switches cleanly to Huawei strength controls.
        host.setAppearance(.aqua)
        buds.applyMockStateForTesting(
            model: .huaweiFreeBudsSE4ANC,
            availableModels: [.redmiBuds8Pro, .huaweiFreeBudsSE4ANC],
            connected: true,
            status: "Connected",
            noise: NoiseSetting(mode: .anc, strength: 1),
            left: Battery(percent: 75, charging: false),
            right: Battery(percent: 75, charging: false),
            caseBattery: Battery(percent: 100, charging: false)
        )
        host.fitToFittingSize(width: 352)
        host.assertLayoutInvariants()
        XCTAssertNotNil(host.findLabel(containing: "HUAWEI FreeBuds SE 4 ANC"))
        try host.renderOffscreenSnapshot(named: "huawei-controls-connected-light")
    }

    func testFirmwareAndSettingsWindowsMaintainOffscreenLayoutInvariants() throws {
        let buds = BudsController.makeForTesting()
        buds.applyMockStateForTesting(
            model: .redmiBuds8Pro,
            connected: false,
            status: "Not connected",
            firmware: "2.3.4"
        )

        let firmwareController = FirmwareWindowController(
            buds: buds,
            updater: MacFirmwareUpdater(),
            onClose: {}
        )
        let firmwareHost = try HeadlessWindowHost(existingWindow: try XCTUnwrap(firmwareController.window))
        defer { firmwareHost.close() }
        XCTAssertEqual(firmwareController.window?.title, "Earbud firmware")
        firmwareHost.assertLayoutInvariants()
        try firmwareHost.renderOffscreenSnapshot(named: "redmi-firmware-light")

        let redmiSettings = EarbudSettingsWindowController(buds: buds, onClose: {})
        let redmiSettingsHost = try HeadlessWindowHost(existingWindow: try XCTUnwrap(redmiSettings.window))
        defer { redmiSettingsHost.close() }
        redmiSettingsHost.assertLayoutInvariants()

        buds.applyMockStateForTesting(
            model: .huaweiFreeBudsSE4ANC,
            connected: false,
            status: "Not connected"
        )
        let huaweiSettings = HuaweiSettingsWindowController(buds: buds, onClose: {})
        let huaweiSettingsHost = try HeadlessWindowHost(existingWindow: try XCTUnwrap(huaweiSettings.window))
        defer { huaweiSettingsHost.close() }
        huaweiSettingsHost.assertLayoutInvariants()
    }
}
