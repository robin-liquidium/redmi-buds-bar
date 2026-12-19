import AppKit
import BudsCore

@MainActor
final class MacFirmwareUpdater {
    private(set) var release: FirmwareService.Release? { didSet { notify() } }
    private(set) var working = false { didSet { notify() } }
    private(set) var downloaded = false { didSet { notify() } }
    private(set) var upToDate = false { didSet { notify() } }
    private(set) var progress: Double? { didSet { notify() } }
    private(set) var message = "" { didSet { notify() } }

    private var image: MMAFirmwareImage?
    private var updateTask: Task<Void, Never>?
    private var observers: [UUID: () -> Void] = [:]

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
        for handler in observers.values { handler() }
    }

    func check(_ buds: BudsController) async {
        guard !working else { return }
        working = true
        defer { working = false }
        release = nil; image = nil; downloaded = false; upToDate = false; progress = nil
        message = "Checking Xiaomi's firmware service…"
        do {
            try await buds.checkFirmwareVersions()
            let result = try await FirmwareService.latest(current: buds.firmware)
            release = result
            reconcileVersion(buds)
            message = upToDate ? "Both earbuds are up to date." : "Firmware \(result.title) is available."
            buds.log?("Official firmware check: version=\(result.title) upToDate=\(upToDate)")
        } catch {
            message = error.localizedDescription
            buds.log?("Firmware check failed: \(message)")
        }
    }

    func download(_ buds: BudsController) async {
        guard !working, let release else { return }
        working = true
        defer { working = false }
        message = "Downloading and validating firmware…"
        do {
            let verified = try await FirmwareService.download(release)
            image = verified; downloaded = true
            message = "Firmware downloaded and verified. Prepare both earbuds before updating."
            buds.log?("Official firmware download verified: version=\(verified.versionName) bytes=\(verified.bytes.count)")
        } catch {
            message = error.localizedDescription
            buds.log?("Firmware download failed: \(message)")
        }
    }

    func startUpdate(_ buds: BudsController) {
        guard !working, let image, !upToDate else { return }
        working = true; progress = 0
        updateTask = Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
                reason: "Updating REDMI Buds firmware"
            )
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                working = false; updateTask = nil
            }
            do {
                try await buds.installFirmware(image) { value, status in
                    self.progress = value; self.message = status
                }
                upToDate = true
                message = "Both earbuds are running firmware \(image.versionName). Update complete."
            } catch {
                message = error is CancellationError ? "Update cancelled." : error.localizedDescription
            }
        }
    }

    func cancel() {
        updateTask?.cancel()
        message = "Cancelling the update…"
    }

    func reconcileVersion(_ buds: BudsController) {
        guard let target = release?.code,
              let primary = MMAFirmwareImage.versionCode(buds.firmware),
              let peer = buds.peerFirmware.flatMap(MMAFirmwareImage.versionCode) else {
            if upToDate { upToDate = false }
            return
        }
        let nextUpToDate = primary >= target && peer >= target
        if upToDate != nextUpToDate { upToDate = nextUpToDate }
        guard nextUpToDate else { return }
        if !working {
            if message != "Both earbuds are up to date." { message = "Both earbuds are up to date." }
            if progress != nil && progress != 1 { progress = 1 }
        }
    }
}

@MainActor
final class FirmwareWindowController: NSWindowController, NSWindowDelegate {
    private let buds: BudsController
    private let updater: MacFirmwareUpdater
    private let onClose: () -> Void

    private let stack: NSStackView
    private var targets: [ActionTarget] = []
    private var budsToken: UUID?
    private var updaterToken: UUID?

    init(buds: BudsController, updater: MacFirmwareUpdater, onClose: @escaping () -> Void) {
        self.buds = buds
        self.updater = updater
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 550),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Earbud firmware"
        window.isReleasedWhenClosed = false
        let (_, formStack) = GroupedFormBuilder.makeScrollDocument(in: window)
        self.stack = formStack

        super.init(window: window)
        window.delegate = self
        window.center()

        budsToken = buds.addObserver { [weak self] in
            guard let self else { return }
            self.updater.reconcileVersion(self.buds)
            self.rebuild()
        }
        updaterToken = updater.addObserver { [weak self] in
            self?.rebuild()
        }
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let budsToken { buds.removeObserver(budsToken) }
    }

    func windowWillClose(_ notification: Notification) {
        if let budsToken {
            buds.removeObserver(budsToken)
            self.budsToken = nil
        }
        if let updaterToken {
            updater.removeObserver(updaterToken)
            self.updaterToken = nil
        }
        onClose()
    }

    private func makeButton(_ title: String, enabled: Bool = true, destructive: Bool = false, action: @escaping () -> Void) -> NSButton {
        let target = ActionTarget { _ in action() }
        targets.append(target)
        let button = NSButton(title: title, target: target, action: #selector(ActionTarget.invoke(_:)))
        button.bezelStyle = .rounded
        button.isEnabled = enabled
        if destructive { button.contentTintColor = .systemRed }
        return button
    }

    private func rebuild() {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        targets.removeAll()

        let primaryVal = NSTextField(labelWithString: buds.firmware.isEmpty ? "Unavailable" : buds.firmware)
        primaryVal.textColor = .secondaryLabelColor
        let peerVal = NSTextField(labelWithString: buds.peerFirmware ?? "Unavailable")
        peerVal.textColor = .secondaryLabelColor
        let installedSection = GroupedFormBuilder.makeSection(
            title: "Installed firmware",
            rows: [
                GroupedFormBuilder.makeRow(label: "Primary earbud", control: primaryVal),
                GroupedFormBuilder.makeRow(label: "Other earbud", control: peerVal),
            ]
        )
        stack.addArrangedSubview(installedSection)
        installedSection.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        var actionRows: [NSView] = [
            GroupedFormBuilder.makeControlRow(makeButton("Check for firmware updates", enabled: !updater.working) { [weak self] in
                guard let self else { return }
                Task { await self.updater.check(self.buds) }
            })
        ]

        if let release = updater.release, !updater.upToDate {
            let availVal = NSTextField(labelWithString: release.title)
            availVal.textColor = .secondaryLabelColor
            actionRows.append(GroupedFormBuilder.makeRow(label: "Available", control: availVal))
            if !release.changeLog.isEmpty {
                actionRows.append(GroupedFormBuilder.makeInfoRow(release.changeLog, color: .labelColor, size: 12))
            }
            if !updater.downloaded {
                actionRows.append(GroupedFormBuilder.makeControlRow(makeButton("Download firmware", enabled: !updater.working) { [weak self] in
                    guard let self else { return }
                    Task { await self.updater.download(self.buds) }
                }))
            } else {
                actionRows.append(GroupedFormBuilder.makeControlRow(makeButton("Update earbuds", enabled: !updater.working) { [weak self] in
                    guard let self else { return }
                    self.updater.startUpdate(self.buds)
                }))
            }
        }

        if updater.working, updater.progress == nil {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            actionRows.append(GroupedFormBuilder.makeControlRow(spinner))
        }

        if let progress = updater.progress {
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.isIndeterminate = false
            bar.minValue = 0
            bar.maxValue = 1
            bar.doubleValue = progress
            bar.translatesAutoresizingMaskIntoConstraints = false
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                bar.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
                bar.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
                bar.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -10),
            ])
            actionRows.append(wrap)
        }

        if !updater.message.isEmpty {
            actionRows.append(GroupedFormBuilder.makeInfoRow(updater.message, color: .labelColor, size: 12, selectable: true))
        }

        if buds.updatingFirmware, let progress = updater.progress, progress < 1 {
            actionRows.append(GroupedFormBuilder.makeControlRow(makeButton("Cancel update", destructive: true) { [weak self] in
                self?.updater.cancel()
            }))
        }

        let actionSection = GroupedFormBuilder.makeSection(rows: actionRows)
        stack.addArrangedSubview(actionSection)
        actionSection.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let prepSection = GroupedFormBuilder.makeSection(
            title: "Before updating",
            rows: [
                GroupedFormBuilder.makeInfoRow(
                    "Charge both earbuds and the case. Put both earbuds in the case and leave the lid open. Disconnect the buds from your iPhone and other devices during the update.",
                    color: .labelColor,
                    size: 12
                ),
                GroupedFormBuilder.makeInfoRow(
                    "Firmware downloads directly from Xiaomi. No Xiaomi app or account is required.",
                    color: .secondaryLabelColor,
                    size: 11
                ),
            ]
        )
        stack.addArrangedSubview(prepSection)
        prepSection.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
}
