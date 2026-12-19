import AppKit
import ServiceManagement

final class AppSettings {
    var alwaysShowMenuBarIcon = UserDefaults.standard.bool(forKey: "alwaysShowMenuBarIcon") {
        didSet {
            guard alwaysShowMenuBarIcon != oldValue else { return }
            UserDefaults.standard.set(alwaysShowMenuBarIcon, forKey: "alwaysShowMenuBarIcon")
            notify()
        }
    }
    private(set) var launchAtLogin = false
    private(set) var needsLoginApproval = false
    private(set) var canCheckForUpdates = true
    private(set) var automaticUpdates = true
    var availableUpdateVersion: String? { updateService.availableUpdate?.shortVersion }
    var error: String? {
        didSet {
            if error != oldValue { notify() }
        }
    }

    let updateService: UpdateService
    private var updateToken: UUID?
    private var observers: [UUID: () -> Void] = [:]

    init(updateService: UpdateService) {
        self.updateService = updateService
        syncFromUpdater()
        updateToken = updateService.addObserver { [weak self] in
            self?.syncFromUpdater()
            self?.notify()
        }
        refreshLoginStatus()
    }

    deinit {
        if let updateToken { updateService.removeObserver(updateToken) }
    }

    @discardableResult
    func addObserver(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    private func notify() {
        for handler in observers.values {
            handler()
        }
    }

    private func syncFromUpdater() {
        canCheckForUpdates = updateService.canCheckForUpdates
        automaticUpdates = updateService.automaticallyChecksForUpdates && updateService.automaticallyDownloadsUpdates
    }

    func refreshLoginStatus() {
        let status = SMAppService.mainApp.status
        let nextEnabled = status == .enabled
        let nextApproval = status == .requiresApproval
        if launchAtLogin != nextEnabled || needsLoginApproval != nextApproval {
            launchAtLogin = nextEnabled
            needsLoginApproval = nextApproval
            notify()
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        error = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = "Could not change launch at login: \(error.localizedDescription)"
        }
        refreshLoginStatus()
    }

    func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setAutomaticUpdates(_ enabled: Bool) {
        updateService.setAutomaticUpdates(enabled)
        syncFromUpdater()
        notify()
    }

    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        updateService.checkForUpdates(userInitiated: true)
    }

    @MainActor
    func triggerAvailableUpdate() {
        NSApp.activate(ignoringOtherApps: true)
        updateService.triggerAvailableUpdate()
    }
}
