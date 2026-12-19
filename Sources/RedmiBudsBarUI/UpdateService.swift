import AppKit
import BudsCore
import Darwin
import Security

/// Lightweight native updater compatible with Sparkle 2's Ed25519-signed `appcast.xml` feed.
/// Uses ephemeral URLSessions (no WebKit, no Sparkle.framework, no persistent Cache.db) and
/// verifies Ed25519 feed + archive signatures plus Apple Developer ID code signing.
final class UpdateService {
    private static let autoCheckKey = "SUEnableAutomaticChecks"
    private static let autoDownloadKey = "SUAutomaticallyUpdate"
    private static let lastCheckKey = "SULastCheckTime"
    private static let nextRetryKey = "SUNextRetryTime"
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let retryInterval: TimeInterval = 60 * 60
    private static let maxArchiveBytes: Int64 = 50 * 1_024 * 1_024
    private static let expectedTeamID = "5S5288W3R7"
    private static let expectedBundleID = InstanceControl.bundleIdentifier

    var log: ((String) -> Void)?
    private let defaults: UserDefaults
    private var observers: [UUID: () -> Void] = [:]
    private var scheduleTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var operationInFlight = false
    private var stagedAppURL: URL?
    private var stagedBuild: Int?
    private var promptedBuild: Int?
    private var replacementLaunched = false
    private var activeDialog: UpdateDialogController?

    private(set) var canCheckForUpdates = true
    private(set) var automaticallyChecksForUpdates: Bool
    private(set) var automaticallyDownloadsUpdates: Bool
    private(set) var availableUpdate: AppcastItem?
    private var availableUpdatePublicKey: String?

    var isBusy: Bool {
        operationInFlight || activeDialog != nil
    }

    var hasStagedUpdate: Bool {
        guard let stagedAppURL, stagedBuild != nil else { return false }
        return FileManager.default.fileExists(atPath: stagedAppURL.path)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.autoCheckKey) == nil {
            automaticallyChecksForUpdates = true
        } else {
            automaticallyChecksForUpdates = defaults.bool(forKey: Self.autoCheckKey)
        }
        if defaults.object(forKey: Self.autoDownloadKey) == nil {
            automaticallyDownloadsUpdates = true
        } else {
            automaticallyDownloadsUpdates = defaults.bool(forKey: Self.autoDownloadKey)
        }
    }

    deinit {
        scheduleTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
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

    func start() {
        observeWake()
        scheduleNextAutomaticCheck()
    }

    func checkForUpdates(userInitiated: Bool = true) {
        performCheck(userInitiated: userInitiated)
    }

    @MainActor
    func triggerAvailableUpdate() {
        guard let item = availableUpdate, let publicKey = availableUpdatePublicKey else {
            checkForUpdates(userInitiated: true)
            return
        }
        promptForUpdate(item: item, publicKey: publicKey, userInitiated: true)
    }

    func setAutomaticUpdates(_ enabled: Bool) {
        automaticallyChecksForUpdates = enabled
        automaticallyDownloadsUpdates = enabled
        defaults.set(enabled, forKey: Self.autoCheckKey)
        defaults.set(enabled, forKey: Self.autoDownloadKey)
        scheduleNextAutomaticCheck()
        notify()
    }

    /// Re-verifies and applies any background-staged update when quitting or handing off while idle.
    /// Returns true if the replacement helper was launched (caller should not spawn the old watcher).
    @discardableResult
    func installStagedUpdateOnQuit(relaunch: Bool = false) -> Bool {
        guard !replacementLaunched,
              let stagedAppURL,
              let stagedBuild,
              FileManager.default.fileExists(atPath: stagedAppURL.path) else { return false }
        do {
            try Self.verifyInstalledApp(at: stagedAppURL, expectedBuild: stagedBuild)
            return launchReplacementHelper(stagedApp: stagedAppURL, expectedBuild: stagedBuild, relaunch: relaunch)
        } catch {
            log?("Refusing to install unverified staged update: \(error.localizedDescription)")
            clearStagedUpdate()
            return false
        }
    }

    private func observeWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.automaticallyChecksForUpdates else { return }
            self.scheduleNextAutomaticCheck()
        }
    }

    private func scheduleNextAutomaticCheck(retryAfterFailure: Bool = false) {
        scheduleTimer?.invalidate()
        scheduleTimer = nil
        guard automaticallyChecksForUpdates else { return }

        let delay: TimeInterval
        if retryAfterFailure {
            let nextRetry = Date().addingTimeInterval(Self.retryInterval)
            defaults.set(nextRetry, forKey: Self.nextRetryKey)
            delay = Self.retryInterval
        } else {
            let lastCheck = defaults.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
            var remaining = Self.checkInterval - Date().timeIntervalSince(lastCheck)
            if let nextRetry = defaults.object(forKey: Self.nextRetryKey) as? Date {
                remaining = max(remaining, nextRetry.timeIntervalSinceNow)
            }
            delay = max(30, remaining)
        }

        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.automaticallyChecksForUpdates else { return }
            self.performCheck(userInitiated: false)
        }
        timer.tolerance = min(900, delay * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        scheduleTimer = timer
    }

    private func setOperationInFlight(_ inFlight: Bool) {
        operationInFlight = inFlight
        canCheckForUpdates = !inFlight
        notify()
    }

    private func clearStagedUpdate() {
        if let existing = stagedAppURL {
            try? FileManager.default.removeItem(at: existing.deletingLastPathComponent())
        }
        stagedAppURL = nil
        stagedBuild = nil
    }

    private func notify() {
        for handler in observers.values {
            handler()
        }
    }

    private var feedURL: URL? {
        (Bundle.main.infoDictionary?["SUFeedURL"] as? String).flatMap(URL.init(string:))
    }

    private var publicKeyBase64: String? {
        Bundle.main.infoDictionary?["SUPublicEDKey"] as? String
    }

    private var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    private var canReplaceCurrentBundle: Bool {
        let currentApp = Bundle.main.bundleURL
        let parentDir = currentApp.deletingLastPathComponent().path
        return currentApp.pathExtension == "app"
            && FileManager.default.isWritableFile(atPath: parentDir)
            && FileManager.default.isWritableFile(atPath: currentApp.path)
    }

    private func performCheck(userInitiated: Bool) {
        guard !operationInFlight else { return }
        guard let feedURL, let publicKey = publicKeyBase64, !publicKey.isEmpty else {
            if userInitiated {
                Task { @MainActor in
                    self.presentDialog(
                        title: "Update check unavailable",
                        message: "This build of Redmi Buds Bar is not configured with a signed update feed.",
                        primaryTitle: "OK"
                    )
                }
            }
            return
        }
        setOperationInFlight(true)

        Task.detached(priority: userInitiated ? .userInitiated : .utility) { [weak self] in
            guard let self else { return }
            do {
                let data = try await BoundedURLFetcher.fetch(url: feedURL, maxBytes: 512 * 1_024)
                guard let verifiedXML = AppcastVerifier.verifiedFeedBytes(data, publicKeyBase64: publicKey) else {
                    throw UpdateError.invalidSignature("The update feed signature could not be verified.")
                }
                let items = try AppcastParser.parse(verifiedXML)
                let latest = AppcastParser.latestEligibleItem(
                    in: items,
                    currentBuild: self.currentBuild,
                    osVersion: ProcessInfo.processInfo.operatingSystemVersion
                )
                await MainActor.run {
                    self.defaults.set(Date(), forKey: Self.lastCheckKey)
                    self.defaults.removeObject(forKey: Self.nextRetryKey)
                    self.scheduleNextAutomaticCheck()
                    self.handleCheckResult(latest, publicKey: publicKey, userInitiated: userInitiated)
                }
            } catch {
                await MainActor.run {
                    self.log?("Update check failed: \(error.localizedDescription)")
                    self.setOperationInFlight(false)
                    self.scheduleNextAutomaticCheck(retryAfterFailure: !userInitiated)
                    if userInitiated {
                        self.presentDialog(
                            title: "Could not check for updates",
                            message: error.localizedDescription,
                            primaryTitle: "OK"
                        )
                    }
                }
            }
        }
    }

    @MainActor
    private func handleCheckResult(_ item: AppcastItem?, publicKey: String, userInitiated: Bool) {
        availableUpdate = item
        availableUpdatePublicKey = item != nil ? publicKey : nil
        guard let item else {
            setOperationInFlight(false)
            if userInitiated {
                presentDialog(
                    title: "You’re up to date!",
                    message: "Redmi Buds Bar \(currentVersion) is currently the newest version available.",
                    primaryTitle: "OK"
                )
            }
            return
        }

        if !userInitiated {
            if automaticallyDownloadsUpdates, canReplaceCurrentBundle {
                if stagedBuild == item.build,
                   let existing = stagedAppURL,
                   FileManager.default.fileExists(atPath: existing.path) {
                    setOperationInFlight(false)
                    return
                }
                downloadAndStage(item: item, publicKey: publicKey, relaunchAfter: false)
                return
            }
            setOperationInFlight(false)
            notify()
            return
        }

        setOperationInFlight(false)
        promptedBuild = item.build
        promptForUpdate(item: item, publicKey: publicKey, userInitiated: true)
    }

    @MainActor
    private func promptForUpdate(item: AppcastItem, publicKey: String, userInitiated: Bool) {
        let notes = item.releaseNotes.isEmpty ? "" : "\n\nWhat’s new:\n\(item.releaseNotes)"
        if !canReplaceCurrentBundle {
            presentDialog(
                title: "A new version of Redmi Buds Bar is available",
                message: "Redmi Buds Bar \(item.shortVersion) is available (you have \(currentVersion)). Move Redmi Buds Bar to Applications for automatic installs, or download the update directly.\(notes)",
                primaryTitle: "Download Update",
                secondaryTitle: "Later",
                activateApp: userInitiated,
                defaultPrimaryKey: userInitiated,
                onPrimary: {
                    NSWorkspace.shared.open(item.downloadURL)
                }
            )
            return
        }

        presentDialog(
            title: "A new version of Redmi Buds Bar is available",
            message: "Redmi Buds Bar \(item.shortVersion) is available (you have \(currentVersion)).\(notes)",
            primaryTitle: "Install and Relaunch",
            secondaryTitle: "Later",
            activateApp: userInitiated,
            defaultPrimaryKey: userInitiated,
            onPrimary: { [weak self] in
                guard let self, !self.operationInFlight else { return }
                if let stagedAppURL = self.stagedAppURL,
                   self.stagedBuild == item.build,
                   FileManager.default.fileExists(atPath: stagedAppURL.path),
                   (try? Self.verifyInstalledApp(at: stagedAppURL, expectedBuild: item.build)) != nil {
                    if self.launchReplacementHelper(stagedApp: stagedAppURL, expectedBuild: item.build, relaunch: true) {
                        NSApp.terminate(nil)
                    } else {
                        self.presentUnwritableBundleDialog(downloadURL: item.downloadURL)
                    }
                } else {
                    self.setOperationInFlight(true)
                    self.downloadAndStage(item: item, publicKey: publicKey, relaunchAfter: true)
                }
            }
        )
    }

    private func downloadAndStage(item: AppcastItem, publicKey: String, relaunchAfter: Bool) {
        clearStagedUpdate()
        Task.detached(priority: relaunchAfter ? .userInitiated : .utility) { [weak self] in
            guard let self else { return }
            do {
                let staged = try await self.fetchVerifyAndStage(item: item, publicKey: publicKey)
                await MainActor.run {
                    self.stagedAppURL = staged
                    self.stagedBuild = item.build
                    self.setOperationInFlight(false)
                    if relaunchAfter {
                        if self.launchReplacementHelper(stagedApp: staged, expectedBuild: item.build, relaunch: true) {
                            NSApp.terminate(nil)
                        } else {
                            self.presentUnwritableBundleDialog(downloadURL: item.downloadURL)
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.log?("Update install failed: \(error.localizedDescription)")
                    self.clearStagedUpdate()
                    self.setOperationInFlight(false)
                    if relaunchAfter {
                        self.presentDialog(
                            title: "Update could not be installed",
                            message: error.localizedDescription,
                            primaryTitle: "OK"
                        )
                    } else {
                        self.scheduleNextAutomaticCheck(retryAfterFailure: true)
                    }
                }
            }
        }
    }

    private func fetchVerifyAndStage(item: AppcastItem, publicKey: String) async throws -> URL {
        guard item.downloadURL.scheme?.lowercased() == "https" else {
            throw UpdateError.unsafeURL
        }
        let archiveData = try await BoundedURLFetcher.fetch(url: item.downloadURL, maxBytes: Self.maxArchiveBytes)
        guard AppcastVerifier.verifyArchiveData(archiveData, signatureBase64: item.edSignature, publicKeyBase64: publicKey) else {
            throw UpdateError.invalidSignature("The downloaded update archive failed Ed25519 signature verification.")
        }

        let fm = FileManager.default
        let stagingBase = InstanceControl.cacheDirectory.appendingPathComponent("staged-update", isDirectory: true)
        try fm.createDirectory(at: stagingBase, withIntermediateDirectories: true)

        let attemptDir = stagingBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: attemptDir, withIntermediateDirectories: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: attemptDir)
            }
        }

        let stagedApp = attemptDir.appendingPathComponent("RedmiBudsBar.app")
        let ext = item.downloadURL.pathExtension.lowercased()
        if ext == "dmg" {
            let dmgURL = attemptDir.appendingPathComponent("update.dmg")
            try archiveData.write(to: dmgURL, options: .atomic)
            defer { try? fm.removeItem(at: dmgURL) }
            let mountPoint = try mountDMG(at: dmgURL)
            defer { unmountDMG(mountPoint: mountPoint) }
            let sourceApp = mountPoint.appendingPathComponent("RedmiBudsBar.app")
            guard fm.fileExists(atPath: sourceApp.path) else {
                throw UpdateError.malformedArchive("The update image does not contain RedmiBudsBar.app.")
            }
            try Self.verifyInstalledApp(at: sourceApp, expectedBuild: item.build)
            try runProcess("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
        } else {
            let zipURL = attemptDir.appendingPathComponent("update.zip")
            try archiveData.write(to: zipURL, options: .atomic)
            defer { try? fm.removeItem(at: zipURL) }
            let extractDir = attemptDir.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: extractDir) }
            try runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path])
            let sourceApp = extractDir.appendingPathComponent("RedmiBudsBar.app")
            guard fm.fileExists(atPath: sourceApp.path) else {
                throw UpdateError.malformedArchive("The update archive does not contain RedmiBudsBar.app.")
            }
            try Self.verifyInstalledApp(at: sourceApp, expectedBuild: item.build)
            try fm.moveItem(at: sourceApp, to: stagedApp)
        }
        try Self.verifyInstalledApp(at: stagedApp, expectedBuild: item.build)

        if let siblings = try? fm.contentsOfDirectory(at: stagingBase, includingPropertiesForKeys: nil) {
            for sibling in siblings where sibling != attemptDir {
                try? fm.removeItem(at: sibling)
            }
        }
        succeeded = true
        return stagedApp
    }

    private func mountDMG(at url: URL) throws -> URL {
        let output = try runProcessOutput(
            "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", url.path]
        )
        guard let plist = try PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPath = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw UpdateError.malformedArchive("Could not mount the update disk image.")
        }
        return URL(fileURLWithPath: mountPath)
    }

    private func unmountDMG(mountPoint: URL) {
        _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", "-quiet", mountPoint.path])
    }

    private static func verifyInstalledApp(at appURL: URL, expectedBuild: Int) throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            throw UpdateError.invalidSignature("Could not read code signature of update.")
        }
        let requirementString = """
            anchor apple generic and identifier "\(expectedBundleID)" \
            and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
            and certificate leaf[subject.OU] = "\(expectedTeamID)"
            """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw UpdateError.invalidSignature("Internal signature requirement error.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(staticCode, flags, requirement)
        guard status == errSecSuccess else {
            throw UpdateError.invalidSignature("Update failed macOS code-signature verification (\(status)).")
        }
        guard let bundle = Bundle(url: appURL),
              let buildString = bundle.infoDictionary?["CFBundleVersion"] as? String,
              let actualBuild = Int(buildString),
              actualBuild == expectedBuild else {
            throw UpdateError.invalidSignature("Update bundle build number does not match the signed feed.")
        }
    }

    /// Native update applier executed before `NSApplication` starts when invoked with
    /// `--apply-update <pid> <srcApp> <dstApp> <stageDir> <expectedBuild> <relaunch>`.
    /// Revalidates the staged Developer ID bundle and destination identity under the exclusive
    /// instance lock immediately before swapping.
    static func runApplierIfRequested(arguments: [String]) -> Bool {
        guard arguments.count == 8,
              arguments[1] == "--apply-update",
              let pid = pid_t(arguments[2]),
              let expectedBuild = Int(arguments[6]) else { return false }

        let srcPath = arguments[3]
        let dstPath = arguments[4]
        let stageDirPath = arguments[5]
        let relaunch = arguments[7] == "1"

        var exited = false
        for _ in 0..<200 {
            if kill(pid, 0) != 0 && errno == ESRCH {
                exited = true
                break
            }
            usleep(50_000)
        }

        let logApplier: (String) -> Void = { message in
            let logURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Logs/RedmiBudsBar.log")
            let line = "\(ISO8601DateFormatter().string(from: Date())) Update applier: \(message)\n"
            if let fh = try? FileHandle(forWritingTo: logURL) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: Data(line.utf8))
                try? fh.close()
            }
        }

        guard exited else {
            logApplier("aborted because parent pid \(pid) did not exit")
            return true
        }

        guard let lock = InstanceLock.acquire(waitMilliseconds: 5_000) else {
            logApplier("aborted because instance lock could not be acquired")
            return true
        }
        defer { lock.release() }

        let fm = FileManager.default
        let srcURL = URL(fileURLWithPath: srcPath)
        let dstURL = URL(fileURLWithPath: dstPath)

        // Confirm destination is a RedmiBudsBar.app bundle before modifying it.
        guard dstURL.pathExtension == "app",
              Bundle(url: dstURL)?.bundleIdentifier == expectedBundleID else {
            logApplier("refused destination with unexpected bundle identifier: \(dstPath)")
            return true
        }

        // Re-verify the exact staged bundle's Developer ID signature and build number right before swap.
        do {
            try verifyInstalledApp(at: srcURL, expectedBuild: expectedBuild)
        } catch {
            logApplier("refused unverified staged bundle: \(error.localizedDescription)")
            try? fm.removeItem(atPath: stageDirPath)
            return true
        }

        var swapped = false
        let swapResult = srcPath.withCString { srcCStr in
            dstPath.withCString { dstCStr in
                renamex_np(srcCStr, dstCStr, UInt32(RENAME_SWAP))
            }
        }
        if swapResult == 0 {
            swapped = true
            try? fm.removeItem(atPath: stageDirPath)
        } else {
            if let tempDir = try? fm.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: dstURL,
                create: true
            ) {
                defer { try? fm.removeItem(at: tempDir) }
                let sameVolCopy = tempDir.appendingPathComponent(dstURL.lastPathComponent)
                let ditto = Process()
                ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                ditto.arguments = [srcURL.path, sameVolCopy.path]
                ditto.standardOutput = FileHandle.nullDevice
                ditto.standardError = FileHandle.nullDevice
                try? ditto.run()
                ditto.waitUntilExit()
                if ditto.terminationStatus == 0,
                   (try? verifyInstalledApp(at: sameVolCopy, expectedBuild: expectedBuild)) != nil {
                    let sameVolSwap = sameVolCopy.path.withCString { s in
                        dstURL.path.withCString { d in
                            renamex_np(s, d, UInt32(RENAME_SWAP))
                        }
                    }
                    if sameVolSwap == 0 || (try? fm.replaceItemAt(dstURL, withItemAt: sameVolCopy)) != nil {
                        swapped = true
                        try? fm.removeItem(atPath: stageDirPath)
                    }
                }
            }
        }

        if swapped {
            logApplier("installed build \(expectedBuild) into \(dstPath)")
        } else {
            logApplier("failed to replace \(dstPath) (errno=\(errno))")
        }

        lock.release()

        if swapped && relaunch {
            let openProc = Process()
            openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            openProc.arguments = [dstPath]
            openProc.standardInput = FileHandle.nullDevice
            openProc.standardOutput = FileHandle.nullDevice
            openProc.standardError = FileHandle.nullDevice
            try? openProc.run()
        }
        return true
    }

    @discardableResult
    private func launchReplacementHelper(stagedApp: URL, expectedBuild: Int, relaunch: Bool) -> Bool {
        guard !replacementLaunched,
              canReplaceCurrentBundle,
              let executableURL = Bundle.main.executableURL else { return false }
        let currentApp = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier

        let process = Process()
        process.executableURL = executableURL
        process.arguments = [
            "--apply-update",
            "\(pid)",
            stagedApp.path,
            currentApp.path,
            stagedApp.deletingLastPathComponent().path,
            "\(expectedBuild)",
            relaunch ? "1" : "0",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            replacementLaunched = true
            stagedAppURL = nil
            stagedBuild = nil
            return true
        } catch {
            log?("Failed to launch updater helper: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    private func presentUnwritableBundleDialog(downloadURL: URL) {
        presentDialog(
            title: "Move Redmi Buds Bar to Applications to auto-update",
            message: "Redmi Buds Bar cannot replace itself at \(Bundle.main.bundleURL.path). You can download the latest release directly instead.",
            primaryTitle: "Download Update",
            secondaryTitle: "Cancel",
            onPrimary: { NSWorkspace.shared.open(downloadURL) }
        )
    }

    @MainActor
    private func presentDialog(
        title: String,
        message: String,
        primaryTitle: String,
        secondaryTitle: String? = nil,
        activateApp: Bool = true,
        defaultPrimaryKey: Bool = true,
        onPrimary: (() -> Void)? = nil
    ) {
        activeDialog?.close()
        let dialog = UpdateDialogController(
            title: title,
            message: message,
            primaryTitle: primaryTitle,
            secondaryTitle: secondaryTitle,
            defaultPrimaryKey: defaultPrimaryKey,
            onPrimary: onPrimary,
            onClose: { [weak self] in
                self?.activeDialog = nil
                self?.notify()
            }
        )
        activeDialog = dialog
        notify()
        if activateApp {
            dialog.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            dialog.window?.orderFrontRegardless()
        }
    }

    private func runProcess(_ path: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.malformedArchive("System tool failed (\(path), status \(process.terminationStatus)).")
        }
    }

    private func runProcessOutput(_ path: String, arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.malformedArchive("System tool failed (\(path), status \(process.terminationStatus)).")
        }
        return data
    }
}

private final class UpdateDialogController: NSWindowController, NSWindowDelegate {
    private let onPrimary: (() -> Void)?
    private let onClose: () -> Void

    init(
        title: String,
        message: String,
        primaryTitle: String,
        secondaryTitle: String?,
        defaultPrimaryKey: Bool,
        onPrimary: (() -> Void)?,
        onClose: @escaping () -> Void
    ) {
        self.onPrimary = onPrimary
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Redmi Buds Bar Updates"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let root = NSView()
        let icon = NSApp.applicationIconImage
            ?? NSImage(systemSymbolName: "earbuds", accessibilityDescription: "Redmi Buds Bar")
            ?? NSImage()
        let logo = NSImageView(image: icon)
        logo.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            logo.widthAnchor.constraint(equalToConstant: 48),
            logo.heightAnchor.constraint(equalToConstant: 48),
        ])

        let titleField = NSTextField(wrappingLabelWithString: title)
        titleField.font = .systemFont(ofSize: 14, weight: .bold)
        let messageField = NSTextField(wrappingLabelWithString: message)
        messageField.font = .systemFont(ofSize: 12)
        messageField.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleField, messageField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 6

        let bodyRow = NSStackView(views: [logo, textStack])
        bodyRow.orientation = .horizontal
        bodyRow.alignment = .top
        bodyRow.spacing = 14

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var buttons: [NSView] = [spacer]
        if let secondaryTitle {
            let secondary = NSButton(title: secondaryTitle, target: self, action: #selector(secondaryTapped))
            secondary.keyEquivalent = "\u{1b}"
            buttons.append(secondary)
        }
        let primary = NSButton(title: primaryTitle, target: self, action: #selector(primaryTapped))
        if defaultPrimaryKey {
            primary.keyEquivalent = "\r"
        }
        buttons.append(primary)

        let buttonRow = NSStackView(views: buttons)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let stack = NSStackView(views: [bodyRow, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: 420),
            bodyRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 420, height: root.fittingSize.height)).size
        window.setFrame(NSRect(origin: .zero, size: size), display: false)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }

    @objc private func primaryTapped() {
        let action = onPrimary
        window?.close()
        action?()
    }

    @objc private func secondaryTapped() {
        window?.close()
    }
}

private enum UpdateError: LocalizedError {
    case unsafeURL
    case invalidSignature(String)
    case malformedArchive(String)

    var errorDescription: String? {
        switch self {
        case .unsafeURL: return "Update URL must use HTTPS."
        case .invalidSignature(let msg): return msg
        case .malformedArchive(let msg): return msg
        }
    }
}
