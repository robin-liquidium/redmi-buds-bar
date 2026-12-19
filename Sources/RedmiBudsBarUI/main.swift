import AppKit
import BudsCore
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let buds = BudsController()
    private let media = NowPlayingController()
    private let firmwareUpdater = MacFirmwareUpdater()
    private let updateService = UpdateService()
    private lazy var settings = AppSettings(updateService: updateService)

    private var lock: InstanceLock?
    private var controlSocket: ControlSocketServer?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var popoverClosedAt: TimeInterval = 0
    private var controlsWindow: NSWindow?
    private var controlsWindowController: ControlsViewController?
    private var earbudSettingsController: NSWindowController?
    private var firmwareWindowController: FirmwareWindowController?
    private var budsToken: UUID?
    private var settingsToken: UUID?
    private var updateToken: UUID?
    private var idleHandoffTimer: Timer?
    private var handingOffToWatcher = false
    private var explicitQuit = false

    private var logFile: FileHandle?
    private let logDateFormatter = ISO8601DateFormatter()

    private var popoverVisible: Bool {
        popover?.isShown == true
    }

    private var hasVisibleWindow: Bool {
        controlsWindow?.isVisible == true
            || earbudSettingsController?.window?.isVisible == true
            || firmwareWindowController?.window?.isVisible == true
    }

    private var shouldShowMenuBarIcon: Bool {
        buds.bluetoothConnected || settings.alwaysShowMenuBarIcon || buds.updatingFirmware
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        guard let acquired = InstanceLock.acquire(waitMilliseconds: 1000) else {
            // If another instance won the lock during a handoff, forward the requested command.
            if args.contains("--enable-login") {
                _ = InstanceControl.sendCommand("enable-login")
            } else if args.contains("--show") {
                _ = InstanceControl.sendCommand("show")
            }
            NSApp.terminate(nil)
            return
        }
        lock = acquired

        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        setupLogging()

        controlSocket = ControlSocketServer { [weak self] command in
            guard let self else { return }
            switch command {
            case "enable-login":
                self.settings.setLaunchAtLogin(true)
                self.showControlsWindow()
            case "quit":
                self.requestExplicitQuit()
            default:
                if !self.popoverVisible {
                    self.showControlsWindow()
                }
            }
        }

        if args.contains("--enable-login") {
            settings.setLaunchAtLogin(true)
        }
        log("Launch at login: enabled=\(settings.launchAtLogin), needsApproval=\(settings.needsLoginApproval)")

        updateService.log = { [weak self] line in self?.log(line) }
        updateService.start()

        budsToken = buds.addObserver { [weak self] in
            self?.syncMenuBarAndIdleState()
        }
        settingsToken = settings.addObserver { [weak self] in
            self?.syncMenuBarAndIdleState()
        }
        updateToken = updateService.addObserver { [weak self] in
            self?.syncMenuBarAndIdleState()
        }

        buds.start()
        syncMenuBarAndIdleState()

        if args.contains("--show") {
            showControlsWindow()
        } else if args.contains("--check-update-bg") {
            updateService.checkForUpdates(userInitiated: false)
        }

        malloc_zone_pressure_relief(nil, 0)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popoverVisible {
            showControlsWindow()
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        buds.updatingFirmware ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        idleHandoffTimer?.invalidate()
        idleHandoffTimer = nil
        media.stop()
        buds.stop()
        controlSocket?.closeSocket()
        controlSocket = nil
        var launchedUpdater = false
        if explicitQuit {
            launchedUpdater = updateService.installStagedUpdateOnQuit(relaunch: false)
        } else if handingOffToWatcher, updateService.hasStagedUpdate {
            // Install any verified background-staged update during idle handoff and relaunch
            // the updated app bundle (which starts the updated headless watcher cleanly).
            launchedUpdater = updateService.installStagedUpdateOnQuit(relaunch: true)
        }
        lock?.release()
        lock = nil
        if handingOffToWatcher && !launchedUpdater {
            _ = InstanceControl.spawnSibling("RedmiBudsBarWatcher")
        }
        try? logFile?.close()
    }

    // MARK: - Menu Bar & Popover

    private func syncMenuBarAndIdleState() {
        let visible = shouldShowMenuBarIcon
        if visible && statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = NSImage(systemSymbolName: "earbuds", accessibilityDescription: "Earbud controls")
                button.setAccessibilityLabel("Earbud controls")
                button.setAccessibilityIdentifier("redmi.status")
                button.target = self
                button.action = #selector(togglePopover(_:))
                button.sendAction(on: [.leftMouseDown])
            }
            statusItem = item
            log("Menu bar visibility: inserted=true")
        } else if !visible, let item = statusItem {
            popover?.performClose(nil)
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            log("Menu bar visibility: inserted=false")
        }
        scheduleIdleHandoffIfNeeded()
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if let popover, popover.isShown {
            popover.performClose(sender)
            return
        }
        // Clicking the status item while a transient popover is open can dismiss it just
        // before the button action fires; ignore that bounce so the click cleanly closes it.
        if ProcessInfo.processInfo.systemUptime - popoverClosedAt < 0.25 {
            return
        }
        let vc = makeControlsViewController()
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        pop.contentViewController = vc
        vc.onPreferredSizeChange = { [weak pop] size in
            pop?.contentSize = size
        }
        pop.contentSize = vc.preferredContentSize
        popover = pop
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()
        pop.contentViewController?.view.window?.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
        onControlsPresented()
    }

    func popoverDidClose(_ notification: Notification) {
        popoverClosedAt = ProcessInfo.processInfo.systemUptime
        popover?.contentViewController = nil
        popover = nil
        onControlsDismissed()
        malloc_zone_pressure_relief(nil, 0)
    }

    // MARK: - Windows

    private func makeControlsViewController() -> ControlsViewController {
        ControlsViewController(
            buds: buds,
            settings: settings,
            media: media,
            checkForUpdates: { [weak self] in self?.settings.checkForUpdates() },
            showEarbudSettings: { [weak self] in self?.showEarbudSettings() },
            showFirmware: { [weak self] in self?.showFirmware() },
            quit: { [weak self] in self?.requestExplicitQuit() }
        )
    }

    private func showControlsWindow() {
        idleHandoffTimer?.invalidate()
        idleHandoffTimer = nil
        if controlsWindow == nil {
            let vc = makeControlsViewController()
            let window = NSWindow(contentViewController: vc)
            window.title = "Redmi Buds Bar"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            vc.onPreferredSizeChange = { [weak window] size in
                guard let window else { return }
                let oldFrame = window.frame
                let newFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
                let newOriginY = oldFrame.maxY - newFrameSize.height
                window.setFrame(NSRect(x: oldFrame.origin.x, y: newOriginY, width: newFrameSize.width, height: newFrameSize.height), display: true)
            }
            window.center()
            controlsWindow = window
            controlsWindowController = vc
        }
        controlsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onControlsPresented()
    }

    private func showEarbudSettings() {
        popover?.performClose(nil)
        if earbudSettingsController == nil {
            if buds.model == .huaweiFreeBudsSE4ANC {
                earbudSettingsController = HuaweiSettingsWindowController(buds: buds) { [weak self] in
                    self?.earbudSettingsController = nil
                    self?.scheduleIdleHandoffIfNeeded()
                    malloc_zone_pressure_relief(nil, 0)
                }
            } else {
                earbudSettingsController = EarbudSettingsWindowController(buds: buds) { [weak self] in
                    self?.earbudSettingsController = nil
                    self?.scheduleIdleHandoffIfNeeded()
                    malloc_zone_pressure_relief(nil, 0)
                }
            }
        }
        earbudSettingsController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showFirmware() {
        popover?.performClose(nil)
        if firmwareWindowController == nil {
            firmwareWindowController = FirmwareWindowController(buds: buds, updater: firmwareUpdater) { [weak self] in
                self?.firmwareWindowController = nil
                self?.scheduleIdleHandoffIfNeeded()
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        firmwareWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === controlsWindow {
            controlsWindow?.contentViewController = nil
            controlsWindow = nil
            controlsWindowController = nil
            onControlsDismissed()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func onControlsPresented() {
        idleHandoffTimer?.invalidate()
        idleHandoffTimer = nil
        media.start()
        buds.setActiveMonitoring(true)
        buds.refresh()
        settings.refreshLoginStatus()
    }

    private func onControlsDismissed() {
        let active = popoverVisible || controlsWindow?.isVisible == true
        buds.setActiveMonitoring(active)
        if !active {
            media.stop()
        }
        scheduleIdleHandoffIfNeeded()
    }

    // MARK: - Idle Handoff to Headless Watcher

    private func scheduleIdleHandoffIfNeeded() {
        let canSleep = !shouldShowMenuBarIcon
            && !popoverVisible
            && !hasVisibleWindow
            && !buds.updatingFirmware
            && !updateService.isBusy
            && !explicitQuit
        if !canSleep {
            idleHandoffTimer?.invalidate()
            idleHandoffTimer = nil
            return
        }
        guard idleHandoffTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.idleHandoffTimer = nil
                guard !self.shouldShowMenuBarIcon,
                      !self.popoverVisible,
                      !self.hasVisibleWindow,
                      !self.buds.updatingFirmware,
                      !self.updateService.isBusy,
                      !self.explicitQuit else { return }
                self.log("No earbuds connected and UI closed; handing off to headless watcher")
                self.handingOffToWatcher = true
                NSApp.terminate(nil)
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        idleHandoffTimer = timer
    }

    private func requestExplicitQuit() {
        guard !buds.updatingFirmware else { return }
        explicitQuit = true
        handingOffToWatcher = false
        NSApp.terminate(nil)
    }

    // MARK: - Main Menu & Logging

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = NSMenu()
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func setupLogging() {
        let logURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/RedmiBudsBar.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        logFile = try? FileHandle(forWritingTo: logURL)
        _ = try? logFile?.seekToEnd()
        buds.log = { [weak self] line in self?.log(line) }
    }

    private func log(_ line: String) {
        guard let file = logFile else { return }
        if (try? file.offset()) ?? 0 > 262_144 {
            try? file.truncate(atOffset: 0)
            try? file.seek(toOffset: 0)
        }
        let entry = "\(logDateFormatter.string(from: Date())) \(line)\n"
        try? file.write(contentsOf: Data(entry.utf8))
    }
}

if UpdateService.runApplierIfRequested(arguments: CommandLine.arguments) {
    exit(0)
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
