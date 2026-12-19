import AppKit
import BudsCore
import MediaCore

/// Pure AppKit controls view used inside both the menu bar `NSPopover` and the standalone
/// Controls `NSWindow`. Matches the SwiftUI layout (352pt width, 20pt padding) with zero
/// SwiftUI/Combine overhead.
final class ControlsViewController: NSViewController {
    private let buds: BudsController
    private let settings: AppSettings
    private let media: NowPlayingController
    private let onCheckForUpdates: () -> Void
    private let onShowEarbudSettings: () -> Void
    private let onShowFirmware: () -> Void
    private let onQuit: () -> Void
    var onPreferredSizeChange: ((NSSize) -> Void)?

    private var budsToken: UUID?
    private var settingsToken: UUID?
    private var mediaToken: UUID?
    private var keyMonitor: Any?

    // Root vertical stack
    private let rootStack = NSStackView()

    // Header
    private let modelTitleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let updateButton = FlatButton(title: "", symbol: "arrow.down.circle.fill", pointSize: 14, weight: .medium, target: nil, action: nil)
    private let gearButton = FlatButton(title: "", symbol: "gearshape", pointSize: 14, weight: .regular, target: nil, action: nil)

    // Multi-model picker
    private let modelPickerRow = NSStackView()
    private let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)

    // Connected section
    private let connectedSection = NSStackView()
    private let leftBatteryCard = BatteryCardView(title: "Left")
    private let rightBatteryCard = BatteryCardView(title: "Right")
    private let caseBatteryCard = BatteryCardView(title: "Case")
    private let offButton = NoiseModeTileButton(mode: .off)
    private let transparencyButton = NoiseModeTileButton(mode: .transparency)
    private let ancButton = NoiseModeTileButton(mode: .anc)

    // Huawei ANC strength picker
    private let huaweiStrengthRow = NSStackView()
    private let huaweiStrengthPopup = NSPopUpButton(frame: .zero, pullsDown: false)

    // Redmi strength slider
    private let redmiStrengthBox = NSStackView()
    private let redmiStrengthTitle = NSTextField(labelWithString: "")
    private let redmiStrengthValue = NSTextField(labelWithString: "")
    private let redmiStrengthSlider = CommitSlider()
    private let redmiStrengthLeftLabel = NSTextField(labelWithString: "")
    private let redmiStrengthMidLabel = NSTextField(labelWithString: "")
    private let redmiStrengthRightLabel = NSTextField(labelWithString: "")
    private var redmiStrengthWidthConstraint: NSLayoutConstraint?
    private var lastRedmiSliderMode: NoiseMode?

    // Confirming state (no layout-shifting row)

    // Now Playing card
    private let mediaCard = NowPlayingCardView()

    // Error banner
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    // Disconnected actions (only shown when disconnected)
    private let disconnectedActionsRow = NSStackView()
    private let reconnectButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let openBluetoothButton = NSButton(title: "Open Bluetooth settings", target: nil, action: nil)

    init(
        buds: BudsController,
        settings: AppSettings,
        media: NowPlayingController,
        checkForUpdates: @escaping () -> Void,
        showEarbudSettings: @escaping () -> Void,
        showFirmware: @escaping () -> Void,
        quit: @escaping () -> Void
    ) {
        self.buds = buds
        self.settings = settings
        self.media = media
        self.onCheckForUpdates = checkForUpdates
        self.onShowEarbudSettings = showEarbudSettings
        self.onShowFirmware = showFirmware
        self.onQuit = quit
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let budsToken { buds.removeObserver(budsToken) }
        if let settingsToken { settings.removeObserver(settingsToken) }
        if let mediaToken { media.removeObserver(mediaToken) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        mediaCard.stopTimeline()
    }

    override func loadView() {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        self.view = container

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 16
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(rootStack)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 352),
            rootStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            rootStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            rootStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            rootStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
        ])

        buildHeader()
        buildModelPicker()
        buildConnectedSection()
        buildMediaCard()
        buildErrorLabel()
        buildDisconnectedActions()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        budsToken = buds.addObserver { [weak self] in self?.refresh() }
        settingsToken = settings.addObserver { [weak self] in self?.refresh() }
        mediaToken = media.addObserver { [weak self] in self?.refreshMedia() }
        refresh()
        refreshMedia()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      event.window === self.view.window,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      event.charactersIgnoringModifiers == " ",
                      self.media.track != nil else {
                    return event
                }
                if self.view.window?.firstResponder is NSTextView
                    || self.view.window?.firstResponder is NSControl
                    || self.view.window?.firstResponder is NoiseModeTileButton {
                    return event
                }
                self.media.togglePlayback()
                return nil
            }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        mediaCard.stopTimeline()
    }

    // MARK: - Build Subviews

    private func buildHeader() {
        let iconCfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        let iconImg = NSImage(systemSymbolName: "earbuds", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconCfg)
        let iconView = NSImageView(image: iconImg ?? NSImage())
        iconView.contentTintColor = .secondaryLabelColor
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        modelTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        modelTitleLabel.lineBreakMode = .byTruncatingTail
        modelTitleLabel.usesSingleLineMode = true
        modelTitleLabel.cell?.truncatesLastVisibleLine = true
        modelTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.usesSingleLineMode = true
        statusLabel.cell?.truncatesLastVisibleLine = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textCol = NSStackView(views: [modelTitleLabel, statusLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 2
        textCol.detachesHiddenViews = true

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        updateButton.target = self
        updateButton.action = #selector(triggerAvailableUpdate)
        updateButton.contentTintColor = .controlAccentColor
        updateButton.setAccessibilityLabel("Update available")
        updateButton.isHidden = true

        gearButton.target = self
        gearButton.action = #selector(gearTapped(_:))
        gearButton.setAccessibilityLabel("Settings")
        gearButton.toolTip = "Settings"
        gearButton.contentTintColor = .secondaryLabelColor

        let trailingActions = NSStackView(views: [updateButton, gearButton])
        trailingActions.orientation = .horizontal
        trailingActions.alignment = .centerY
        trailingActions.spacing = 8
        trailingActions.detachesHiddenViews = true
        trailingActions.setContentHuggingPriority(.required, for: .horizontal)

        let headerRow = NSStackView(views: [iconView, textCol, headerSpacer, trailingActions])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        rootStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildModelPicker() {
        let label = NSTextField(labelWithString: "Earbuds")
        label.font = .systemFont(ofSize: 12)
        label.setContentHuggingPriority(.required, for: .horizontal)

        modelPopup.target = self
        modelPopup.action = #selector(modelPicked(_:))
        modelPopup.controlSize = .small

        modelPickerRow.orientation = .horizontal
        modelPickerRow.alignment = .centerY
        modelPickerRow.spacing = 8
        modelPickerRow.addArrangedSubview(label)
        modelPickerRow.addArrangedSubview(modelPopup)
        rootStack.addArrangedSubview(modelPickerRow)
        modelPickerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildConnectedSection() {
        connectedSection.orientation = .vertical
        connectedSection.alignment = .leading
        connectedSection.spacing = 14
        connectedSection.detachesHiddenViews = true

        // Battery row
        let batteryRow = NSStackView(views: [leftBatteryCard, rightBatteryCard, caseBatteryCard])
        batteryRow.orientation = .horizontal
        batteryRow.distribution = .fillEqually
        batteryRow.spacing = 8
        connectedSection.addArrangedSubview(batteryRow)
        batteryRow.widthAnchor.constraint(equalTo: connectedSection.widthAnchor).isActive = true

        let noiseHeader = NSTextField(labelWithString: "Noise control")
        noiseHeader.font = .systemFont(ofSize: 12, weight: .semibold)
        noiseHeader.setContentHuggingPriority(.required, for: .horizontal)

        // Huawei ANC strength picker placed flush-right in the Noise control header row
        // so switching modes has zero vertical layout shift and no trailing blank row.
        let hLabel = NSTextField(labelWithString: "ANC")
        hLabel.font = .systemFont(ofSize: 11)
        hLabel.textColor = .secondaryLabelColor
        hLabel.setContentHuggingPriority(.required, for: .horizontal)
        huaweiStrengthPopup.controlSize = .small
        huaweiStrengthPopup.font = .systemFont(ofSize: 11)
        huaweiStrengthPopup.target = self
        huaweiStrengthPopup.action = #selector(huaweiStrengthPicked(_:))
        huaweiStrengthRow.orientation = .horizontal
        huaweiStrengthRow.alignment = .centerY
        huaweiStrengthRow.spacing = 6
        huaweiStrengthRow.addArrangedSubview(hLabel)
        huaweiStrengthRow.addArrangedSubview(huaweiStrengthPopup)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let noiseHeaderRow = NSStackView(views: [noiseHeader, headerSpacer, huaweiStrengthRow])
        noiseHeaderRow.orientation = .horizontal
        noiseHeaderRow.alignment = .centerY
        noiseHeaderRow.spacing = 8
        noiseHeaderRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        connectedSection.addArrangedSubview(noiseHeaderRow)
        noiseHeaderRow.widthAnchor.constraint(equalTo: connectedSection.widthAnchor).isActive = true

        // Mode buttons
        offButton.onPress = { [weak self] in self?.buds.setMode(.off) }
        transparencyButton.onPress = { [weak self] in self?.buds.setMode(.transparency) }
        ancButton.onPress = { [weak self] in self?.buds.setMode(.anc) }

        let modesRow = NSStackView(views: [offButton, transparencyButton, ancButton])
        modesRow.orientation = .horizontal
        modesRow.distribution = .fillEqually
        modesRow.alignment = .top
        modesRow.spacing = 8
        connectedSection.addArrangedSubview(modesRow)
        modesRow.widthAnchor.constraint(equalTo: connectedSection.widthAnchor).isActive = true

        // Redmi strength slider (only attached when visible so hidden modes leave zero blank space)
        redmiStrengthBox.orientation = .vertical
        redmiStrengthBox.alignment = .leading
        redmiStrengthBox.spacing = 6

        redmiStrengthTitle.font = .systemFont(ofSize: 11)
        redmiStrengthValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        redmiStrengthValue.textColor = .secondaryLabelColor
        let spacer1 = NSView()
        spacer1.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let sliderHeader = NSStackView(views: [redmiStrengthTitle, spacer1, redmiStrengthValue])
        sliderHeader.orientation = .horizontal
        sliderHeader.alignment = .centerY
        redmiStrengthBox.addArrangedSubview(sliderHeader)
        sliderHeader.widthAnchor.constraint(equalTo: redmiStrengthBox.widthAnchor).isActive = true

        redmiStrengthSlider.allowsTickMarkValuesOnly = false
        redmiStrengthSlider.onChange = { [weak self] val in
            guard let self, let mode = self.buds.noise?.mode else { return }
            let clamped = UInt8(clamping: Int(val.rounded()))
            self.redmiStrengthValue.stringValue = mode.strengthLabel(clamped)
            self.redmiStrengthSlider.setAccessibilityValue(mode.strengthLabel(clamped))
        }
        redmiStrengthSlider.onCommit = { [weak self] val in
            guard let self,
                  !self.buds.changing,
                  !self.buds.updatingFirmware,
                  let current = self.buds.noise else { return }
            let strength = UInt8(clamping: Int(val.rounded()))
            if strength != current.strength {
                self.buds.setStrength(strength, for: current.mode)
            }
        }
        redmiStrengthBox.addArrangedSubview(redmiStrengthSlider)
        redmiStrengthSlider.widthAnchor.constraint(equalTo: redmiStrengthBox.widthAnchor).isActive = true

        for lbl in [redmiStrengthLeftLabel, redmiStrengthMidLabel, redmiStrengthRightLabel] {
            lbl.font = .systemFont(ofSize: 10)
            lbl.textColor = .secondaryLabelColor
        }
        let sLeft = NSView(); sLeft.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let sRight = NSView(); sRight.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let sliderFooter = NSStackView(views: [redmiStrengthLeftLabel, sLeft, redmiStrengthMidLabel, sRight, redmiStrengthRightLabel])
        sliderFooter.orientation = .horizontal
        redmiStrengthBox.addArrangedSubview(sliderFooter)
        sliderFooter.widthAnchor.constraint(equalTo: redmiStrengthBox.widthAnchor).isActive = true

        rootStack.addArrangedSubview(connectedSection)
        connectedSection.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildMediaCard() {
        mediaCard.onOpenSource = { [weak self] in self?.media.openSource() }
        mediaCard.onPrevious = { [weak self] in self?.media.previousTrack() }
        mediaCard.onTogglePlay = { [weak self] in self?.media.togglePlayback() }
        mediaCard.onNext = { [weak self] in self?.media.nextTrack() }
        mediaCard.onSeek = { [weak self] seconds in self?.media.seek(to: seconds) }
        rootStack.addArrangedSubview(mediaCard)
        mediaCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildErrorLabel() {
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemOrange
        errorLabel.maximumNumberOfLines = 0
        errorLabel.preferredMaxLayoutWidth = 312
        rootStack.addArrangedSubview(errorLabel)
        errorLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildDisconnectedActions() {
        reconnectButton.bezelStyle = .rounded
        reconnectButton.controlSize = .small
        reconnectButton.font = .systemFont(ofSize: 11)
        reconnectButton.target = self
        reconnectButton.action = #selector(reconnectTapped)

        openBluetoothButton.bezelStyle = .rounded
        openBluetoothButton.controlSize = .small
        openBluetoothButton.font = .systemFont(ofSize: 11)
        openBluetoothButton.target = self
        openBluetoothButton.action = #selector(openBluetoothSettings)

        disconnectedActionsRow.orientation = .horizontal
        disconnectedActionsRow.alignment = .centerY
        disconnectedActionsRow.spacing = 8
        disconnectedActionsRow.addArrangedSubview(reconnectButton)
        disconnectedActionsRow.addArrangedSubview(openBluetoothButton)
        rootStack.addArrangedSubview(disconnectedActionsRow)
    }

    // MARK: - Refresh State

    func refresh() {
        modelTitleLabel.stringValue = buds.model.title
        statusLabel.stringValue = buds.status
        statusLabel.isHidden = buds.connected

        // Multi-model picker
        let showPicker = buds.availableModels.count > 1
        modelPickerRow.isHidden = !showPicker
        if showPicker {
            modelPopup.removeAllItems()
            for model in buds.availableModels {
                modelPopup.addItem(withTitle: model.title)
                modelPopup.lastItem?.representedObject = model
            }
            if let idx = buds.availableModels.firstIndex(of: buds.model) {
                modelPopup.selectItem(at: idx)
            }
            modelPopup.isEnabled = !buds.changing && !buds.updatingFirmware
        }

        // Connected section
        connectedSection.isHidden = !buds.connected
        if buds.connected {
            leftBatteryCard.update(buds.left)
            rightBatteryCard.update(buds.right)
            caseBatteryCard.update(buds.caseBattery)

            let controlsAvailable = buds.connected && buds.noise != nil && !buds.updatingFirmware
            let controlsInteractive = controlsAvailable && !buds.changing
            offButton.update(selected: buds.noise?.mode == .off, enabled: controlsInteractive, dimmed: !controlsAvailable)
            transparencyButton.update(selected: buds.noise?.mode == .transparency, enabled: controlsInteractive, dimmed: !controlsAvailable)
            ancButton.update(selected: buds.noise?.mode == .anc, enabled: controlsInteractive, dimmed: !controlsAvailable)

            // Strength controls
            if buds.model == .huaweiFreeBudsSE4ANC, let noise = buds.noise, noise.mode == .anc {
                huaweiStrengthRow.isHidden = false
                setRedmiStrengthVisible(false)
                huaweiStrengthPopup.removeAllItems()
                if !HuaweiSettings.ancLevels.contains(where: { $0.id == noise.strength }) {
                    huaweiStrengthPopup.addItem(withTitle: "Device level (\(noise.strength))")
                    huaweiStrengthPopup.lastItem?.tag = Int(noise.strength)
                }
                for level in HuaweiSettings.ancLevels {
                    huaweiStrengthPopup.addItem(withTitle: level.title)
                    huaweiStrengthPopup.lastItem?.tag = Int(level.id)
                }
                huaweiStrengthPopup.selectItem(withTag: Int(noise.strength))
                huaweiStrengthPopup.isEnabled = !buds.changing
            } else if buds.model == .redmiBuds8Pro, let noise = buds.noise, let range = noise.mode.strengthRange {
                huaweiStrengthRow.isHidden = true
                setRedmiStrengthVisible(true)
                redmiStrengthTitle.stringValue = noise.mode == .anc ? "Noise cancelling strength" : "Transparency"
                redmiStrengthSlider.minValue = Double(range.lowerBound)
                redmiStrengthSlider.maxValue = Double(range.upperBound)
                redmiStrengthSlider.numberOfTickMarks = Int(range.upperBound - range.lowerBound) + 1
                redmiStrengthSlider.allowsTickMarkValuesOnly = true
                if !redmiStrengthSlider.isDragging || lastRedmiSliderMode != noise.mode {
                    redmiStrengthSlider.doubleValue = Double(noise.strength)
                    redmiStrengthValue.stringValue = noise.mode.strengthLabel(noise.strength)
                }
                lastRedmiSliderMode = noise.mode
                redmiStrengthSlider.isEnabled = buds.connected && !buds.changing && !buds.updatingFirmware
                redmiStrengthSlider.setAccessibilityLabel(noise.mode == .anc ? "Noise cancelling strength" : "Transparency preset")
                redmiStrengthSlider.setAccessibilityValue(noise.mode.strengthLabel(UInt8(clamping: Int(redmiStrengthSlider.doubleValue.rounded()))))
                redmiStrengthSlider.setAccessibilityIdentifier("strength.\(noise.mode.rawValue)")

                redmiStrengthLeftLabel.stringValue = noise.mode == .anc ? "Less" : "Regular"
                redmiStrengthMidLabel.stringValue = noise.mode == .transparency ? "Voice" : ""
                redmiStrengthMidLabel.isHidden = noise.mode != .transparency
                redmiStrengthRightLabel.stringValue = noise.mode == .anc ? "More" : "Ambient"
            } else {
                huaweiStrengthRow.isHidden = true
                setRedmiStrengthVisible(false)
            }
        }

        // Error banner
        if let err = settings.error ?? buds.lastError, !err.isEmpty {
            errorLabel.stringValue = err
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }

        // Top-right update indicator (only visible when a newer verified version is available)
        if let updateVersion = settings.availableUpdateVersion {
            updateButton.isHidden = false
            updateButton.isEnabled = !buds.updatingFirmware
            let tip = "Update available: Redmi Buds Bar \(updateVersion)"
            updateButton.toolTip = tip
            updateButton.setAccessibilityLabel(tip)
        } else {
            updateButton.isHidden = true
        }

        // Disconnected actions
        disconnectedActionsRow.isHidden = buds.connected
        reconnectButton.isEnabled = !buds.changing && !buds.updatingFirmware && !buds.controlConnectionTimedOut

        updatePreferredSize()
    }

    private func setRedmiStrengthVisible(_ visible: Bool) {
        if visible {
            if redmiStrengthBox.superview == nil {
                connectedSection.addArrangedSubview(redmiStrengthBox)
                redmiStrengthWidthConstraint = redmiStrengthBox.widthAnchor.constraint(equalTo: connectedSection.widthAnchor)
                redmiStrengthWidthConstraint?.isActive = true
            }
            redmiStrengthBox.isHidden = false
        } else if redmiStrengthBox.superview != nil {
            redmiStrengthWidthConstraint?.isActive = false
            redmiStrengthWidthConstraint = nil
            connectedSection.removeArrangedSubview(redmiStrengthBox)
            redmiStrengthBox.removeFromSuperview()
        }
    }

    private func refreshMedia() {
        mediaCard.update(
            track: media.track,
            artwork: media.artwork,
            sourceName: media.sourceName,
            sourceIcon: media.sourceIcon,
            error: media.error
        )
        updatePreferredSize()
    }

    private func updatePreferredSize() {
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        let size = NSSize(width: 352, height: max(120, ceil(fitting.height)))
        if preferredContentSize != size {
            preferredContentSize = size
            onPreferredSizeChange?(size)
        }
    }

    // MARK: - Actions

    @objc private func modelPicked(_ sender: NSPopUpButton) {
        if let selected = sender.selectedItem?.representedObject as? EarbudModel {
            buds.selectModel(selected)
        }
    }

    @objc private func huaweiStrengthPicked(_ sender: NSPopUpButton) {
        guard let item = sender.selectedItem else { return }
        buds.setStrength(UInt8(clamping: item.tag), for: .anc)
    }

    @objc private func reconnectTapped() {
        buds.reconnect()
    }

    @objc private func quitTapped() {
        onQuit()
    }

    @objc private func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func gearTapped(_ sender: NSButton) {
        settings.refreshLoginStatus()
        let menu = NSMenu()
        menu.autoenablesItems = false

        let alwaysShowItem = NSMenuItem(title: "Always show menu bar icon", action: #selector(toggleAlwaysShow), keyEquivalent: "")
        alwaysShowItem.target = self
        alwaysShowItem.state = settings.alwaysShowMenuBarIcon ? .on : .off
        menu.addItem(alwaysShowItem)

        let loginItem = NSMenuItem(title: "Launch at login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = settings.launchAtLogin ? .on : .off
        menu.addItem(loginItem)

        if settings.needsLoginApproval {
            let approvalItem = NSMenuItem(title: "Allow in Login Items…", action: #selector(openLoginItems), keyEquivalent: "")
            approvalItem.target = self
            menu.addItem(approvalItem)
        }

        let autoUpdatesItem = NSMenuItem(title: "Automatic updates", action: #selector(toggleAutomaticUpdates), keyEquivalent: "")
        autoUpdatesItem.target = self
        autoUpdatesItem.state = settings.automaticUpdates ? .on : .off
        menu.addItem(autoUpdatesItem)

        let checkUpdatesItem = NSMenuItem(title: "Check for app updates…", action: #selector(triggerCheckUpdates), keyEquivalent: "")
        checkUpdatesItem.target = self
        checkUpdatesItem.isEnabled = settings.canCheckForUpdates && !buds.updatingFirmware
        menu.addItem(checkUpdatesItem)

        let earbudSettingsItem = NSMenuItem(title: "Earbud settings…", action: #selector(triggerEarbudSettings), keyEquivalent: "")
        earbudSettingsItem.target = self
        menu.addItem(earbudSettingsItem)

        if buds.model == .redmiBuds8Pro {
            let firmwareItem = NSMenuItem(title: "Earbud firmware…", action: #selector(triggerFirmware), keyEquivalent: "")
            firmwareItem.target = self
            menu.addItem(firmwareItem)
        }

        menu.addItem(.separator())

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let versionItem = NSMenuItem(title: "Redmi Buds Bar \(version)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        if !buds.firmware.isEmpty {
            let fwItem = NSMenuItem(title: "Earbuds firmware \(buds.firmware)", action: nil, keyEquivalent: "")
            fwItem.isEnabled = false
            menu.addItem(fwItem)
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Redmi Buds Bar", action: #selector(quitTapped), keyEquivalent: "")
        quitItem.target = self
        quitItem.isEnabled = !buds.updatingFirmware
        menu.addItem(quitItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func triggerAvailableUpdate() { settings.triggerAvailableUpdate() }

    @objc private func toggleAlwaysShow() { settings.alwaysShowMenuBarIcon.toggle() }
    @objc private func toggleLaunchAtLogin() { settings.setLaunchAtLogin(!settings.launchAtLogin) }
    @objc private func openLoginItems() { settings.openLoginSettings() }
    @objc private func toggleAutomaticUpdates() { settings.setAutomaticUpdates(!settings.automaticUpdates) }
    @objc private func triggerCheckUpdates() { onCheckForUpdates() }
    @objc private func triggerEarbudSettings() { onShowEarbudSettings() }
    @objc private func triggerFirmware() { onShowFirmware() }
}

// MARK: - Battery Card

private final class BatteryCardView: RoundedCardView {
    private let titleText: String
    private let boltView = NSImageView()
    private let valueLabel = NSTextField(labelWithString: "—")

    init(title: String) {
        self.titleText = title
        super.init(cornerRadius: 10)
        translatesAutoresizingMaskIntoConstraints = false

        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 11)
        header.textColor = .secondaryLabelColor
        header.alignment = .center

        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        boltView.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        boltView.contentTintColor = .systemGreen
        boltView.isHidden = true

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        valueLabel.alignment = .center

        let valueRow = NSStackView(views: [boltView, valueLabel])
        valueRow.orientation = .horizontal
        valueRow.alignment = .centerY
        valueRow.spacing = 4

        let stack = NSStackView(views: [header, valueRow])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ battery: Battery?) {
        boltView.isHidden = battery?.charging != true
        valueLabel.stringValue = battery.map { "\($0.percent)%" } ?? "—"
        setAccessibilityLabel("\(titleText) battery, \(battery.map { "\($0.percent) percent" } ?? "unavailable")")
    }
}

// MARK: - Noise Mode Tile Button

private final class NoiseModeTileButton: RoundedCardView {
    let mode: NoiseMode
    var onPress: (() -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private var isSelected = false
    private var isEnabled = true
    private var isPressed = false

    init(mode: NoiseMode) {
        self.mode = mode
        super.init(cornerRadius: 12)
        translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        iconView.image = NSImage(systemSymbolName: mode.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.heightAnchor.constraint(equalToConstant: 27).isActive = true

        titleLabel.stringValue = mode.title
        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.alignment = .center
        titleLabel.maximumNumberOfLines = 2
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.heightAnchor.constraint(equalToConstant: 29).isActive = true

        let stack = NSStackView(views: [iconView, titleLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])

        fillColorProvider = { [weak self] in
            guard let self else { return .clear }
            if self.isSelected {
                return self.isPressed ? NSColor.controlAccentColor.blended(withFraction: 0.15, of: .black) ?? .controlAccentColor : .controlAccentColor
            }
            return NSColor.labelColor.withAlphaComponent(self.isPressed ? 0.11 : 0.055)
        }

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(mode.title)
        setAccessibilityIdentifier("noise.\(mode.rawValue)")
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(selected: Bool, enabled: Bool, dimmed: Bool = false) {
        isSelected = selected
        isEnabled = enabled
        alphaValue = dimmed ? 0.45 : 1.0
        let fg: NSColor = selected ? .white : .labelColor
        iconView.contentTintColor = fg
        titleLabel.textColor = fg
        setAccessibilityValue(selected ? "Selected" : "Not selected")
        setAccessibilityEnabled(enabled)
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        needsDisplay = true
        guard isEnabled, wasPressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onPress?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress?()
        return true
    }
}

// MARK: - Now Playing Card

private final class NowPlayingCardView: RoundedCardView {
    var onOpenSource: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onNext: (() -> Void)?
    var onSeek: ((TimeInterval) -> Void)?

    private let stack = NSStackView()

    // Active track container
    private let activeContainer = NSStackView()
    private let artworkBox = RoundedCardView(cornerRadius: 8, fill: { NSColor.labelColor.withAlphaComponent(0.08) })
    private let artworkImageView = NSImageView()
    private let artworkPlaceholder = NSImageView()
    private let trackTitleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")
    private let sourceButton = NSButton(title: "", target: nil, action: nil)
    private let sourceIconView = NSImageView()
    private let sourceNameLabel = NSTextField(labelWithString: "")

    private let prevButton = FlatButton(title: "", symbol: "backward.end.fill", pointSize: 16, weight: .semibold, target: nil, action: nil)
    private let playButton = FlatButton(title: "", symbol: "play.fill", pointSize: 23, weight: .semibold, target: nil, action: nil)
    private let nextButton = FlatButton(title: "", symbol: "forward.end.fill", pointSize: 16, weight: .semibold, target: nil, action: nil)

    private let timelineBox = NSStackView()
    private let timelineSlider = CommitSlider()
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let remainingLabel = NSTextField(labelWithString: "−0:00")

    // Empty state container
    private let emptyRow = NSStackView()

    // Error
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    private var currentTrack: NowPlayingTrack?
    private var timelineTimer: Timer?

    init() {
        super.init(cornerRadius: 12)
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])

        buildActiveSection()
        buildEmptySection()

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemOrange
        errorLabel.maximumNumberOfLines = 0
        errorLabel.preferredMaxLayoutWidth = 288
        errorLabel.isHidden = true
        stack.addArrangedSubview(errorLabel)

        setAccessibilityElement(false)
        setAccessibilityLabel("Now playing")
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        stopTimeline()
    }

    private func buildActiveSection() {
        activeContainer.orientation = .vertical
        activeContainer.alignment = .leading
        activeContainer.spacing = 12

        // Artwork 64x64
        artworkBox.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            artworkBox.widthAnchor.constraint(equalToConstant: 64),
            artworkBox.heightAnchor.constraint(equalToConstant: 64),
        ])

        artworkImageView.wantsLayer = true
        artworkImageView.layer?.contentsGravity = .resizeAspectFill
        artworkImageView.layer?.masksToBounds = true
        artworkImageView.imageScaling = .scaleNone
        artworkImageView.translatesAutoresizingMaskIntoConstraints = false
        artworkBox.addSubview(artworkImageView)
        NSLayoutConstraint.activate([
            artworkImageView.topAnchor.constraint(equalTo: artworkBox.topAnchor),
            artworkImageView.bottomAnchor.constraint(equalTo: artworkBox.bottomAnchor),
            artworkImageView.leadingAnchor.constraint(equalTo: artworkBox.leadingAnchor),
            artworkImageView.trailingAnchor.constraint(equalTo: artworkBox.trailingAnchor),
        ])

        let noteCfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        artworkPlaceholder.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
            .withSymbolConfiguration(noteCfg)
        artworkPlaceholder.contentTintColor = .secondaryLabelColor
        artworkPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        artworkBox.addSubview(artworkPlaceholder)
        NSLayoutConstraint.activate([
            artworkPlaceholder.centerXAnchor.constraint(equalTo: artworkBox.centerXAnchor),
            artworkPlaceholder.centerYAnchor.constraint(equalTo: artworkBox.centerYAnchor),
        ])

        trackTitleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        trackTitleLabel.lineBreakMode = .byTruncatingTail
        trackTitleLabel.usesSingleLineMode = true
        trackTitleLabel.maximumNumberOfLines = 1
        trackTitleLabel.cell?.truncatesLastVisibleLine = true
        trackTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        artistLabel.font = .systemFont(ofSize: 11)
        artistLabel.textColor = .secondaryLabelColor
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.usesSingleLineMode = true
        artistLabel.maximumNumberOfLines = 1
        artistLabel.cell?.truncatesLastVisibleLine = true
        artistLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Clickable source button
        sourceIconView.translatesAutoresizingMaskIntoConstraints = false
        sourceIconView.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([
            sourceIconView.widthAnchor.constraint(equalToConstant: 12),
            sourceIconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        sourceNameLabel.font = .systemFont(ofSize: 10)
        sourceNameLabel.textColor = .secondaryLabelColor
        sourceNameLabel.lineBreakMode = .byTruncatingTail
        sourceNameLabel.usesSingleLineMode = true
        sourceNameLabel.cell?.truncatesLastVisibleLine = true
        sourceNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let sourceStack = NSStackView(views: [sourceIconView, sourceNameLabel])
        sourceStack.orientation = .horizontal
        sourceStack.alignment = .centerY
        sourceStack.spacing = 4
        sourceStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourceStack.translatesAutoresizingMaskIntoConstraints = false

        sourceButton.isBordered = false
        sourceButton.title = ""
        sourceButton.target = self
        sourceButton.action = #selector(openSourceTapped)
        sourceButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourceButton.translatesAutoresizingMaskIntoConstraints = false
        sourceButton.addSubview(sourceStack)
        NSLayoutConstraint.activate([
            sourceStack.topAnchor.constraint(equalTo: sourceButton.topAnchor),
            sourceStack.bottomAnchor.constraint(equalTo: sourceButton.bottomAnchor),
            sourceStack.leadingAnchor.constraint(equalTo: sourceButton.leadingAnchor),
            sourceStack.trailingAnchor.constraint(equalTo: sourceButton.trailingAnchor),
        ])

        let metaStack = NSStackView(views: [trackTitleLabel, artistLabel, sourceButton])
        metaStack.orientation = .vertical
        metaStack.alignment = .leading
        metaStack.spacing = 4
        metaStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trackTitleLabel.widthAnchor.constraint(lessThanOrEqualTo: metaStack.widthAnchor).isActive = true
        artistLabel.widthAnchor.constraint(lessThanOrEqualTo: metaStack.widthAnchor).isActive = true
        sourceButton.widthAnchor.constraint(lessThanOrEqualTo: metaStack.widthAnchor).isActive = true

        let topRow = NSStackView(views: [artworkBox, metaStack])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 12
        activeContainer.addArrangedSubview(topRow)
        topRow.widthAnchor.constraint(equalTo: activeContainer.widthAnchor).isActive = true

        // Transport controls
        for (btn, id, tip) in [
            (prevButton, "media.previous-track", "Previous track"),
            (playButton, "media.play", "Play"),
            (nextButton, "media.next-track", "Next track"),
        ] {
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: 36).isActive = true
            btn.heightAnchor.constraint(equalToConstant: 32).isActive = true
            btn.contentTintColor = .labelColor
            btn.toolTip = tip
            btn.setAccessibilityLabel(tip)
            btn.setAccessibilityIdentifier(id)
        }
        prevButton.target = self; prevButton.action = #selector(previousTapped)
        playButton.target = self; playButton.action = #selector(togglePlayTapped)
        nextButton.target = self; nextButton.action = #selector(nextTapped)

        let spL = NSView(); spL.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let spR = NSView(); spR.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let controlsRow = NSStackView(views: [spL, prevButton, playButton, nextButton, spR])
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 24
        activeContainer.addArrangedSubview(controlsRow)
        controlsRow.widthAnchor.constraint(equalTo: activeContainer.widthAnchor).isActive = true
        spL.widthAnchor.constraint(equalTo: spR.widthAnchor).isActive = true

        // Timeline
        timelineBox.orientation = .vertical
        timelineBox.alignment = .leading
        timelineBox.spacing = 2

        timelineSlider.controlSize = .mini
        timelineSlider.setAccessibilityLabel("Playback position")
        timelineSlider.setAccessibilityIdentifier("media.position")
        timelineSlider.onChange = { [weak self] val in
            guard let self, let track = self.currentTrack else { return }
            self.updateTimeLabels(elapsed: val, duration: track.duration)
        }
        timelineSlider.onCommit = { [weak self] val in
            self?.onSeek?(val)
        }
        timelineBox.addArrangedSubview(timelineSlider)
        timelineSlider.widthAnchor.constraint(equalTo: timelineBox.widthAnchor).isActive = true

        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        elapsedLabel.textColor = .secondaryLabelColor
        remainingLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        remainingLabel.textColor = .secondaryLabelColor
        let timeSp = NSView(); timeSp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let timeRow = NSStackView(views: [elapsedLabel, timeSp, remainingLabel])
        timeRow.orientation = .horizontal
        timelineBox.addArrangedSubview(timeRow)
        timeRow.widthAnchor.constraint(equalTo: timelineBox.widthAnchor).isActive = true

        activeContainer.addArrangedSubview(timelineBox)
        timelineBox.widthAnchor.constraint(equalTo: activeContainer.widthAnchor).isActive = true
    }

    private func buildEmptySection() {
        let cfg = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        let note = NSImageView(image: NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) ?? NSImage())
        note.contentTintColor = .secondaryLabelColor

        let title = NSTextField(labelWithString: "Nothing playing")
        title.font = .systemFont(ofSize: 12, weight: .medium)
        let sub = NSTextField(labelWithString: "Start music or a video in any app.")
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor

        let textCol = NSStackView(views: [title, sub])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 3

        emptyRow.orientation = .horizontal
        emptyRow.alignment = .centerY
        emptyRow.spacing = 10
        emptyRow.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        emptyRow.addArrangedSubview(note)
        emptyRow.addArrangedSubview(textCol)
        stack.addArrangedSubview(emptyRow)
    }

    private var activeWidthConstraint: NSLayoutConstraint?

    func update(track: NowPlayingTrack?, artwork: NSImage?, sourceName: String, sourceIcon: NSImage?, error: String?) {
        currentTrack = track
        if let track {
            if emptyRow.superview != nil {
                stack.removeArrangedSubview(emptyRow)
                emptyRow.removeFromSuperview()
            }
            if activeContainer.superview == nil {
                stack.insertArrangedSubview(activeContainer, at: 0)
                activeWidthConstraint = activeContainer.widthAnchor.constraint(equalTo: stack.widthAnchor)
                activeWidthConstraint?.isActive = true
            }
            activeContainer.isHidden = false

            if let artwork {
                artworkImageView.image = nil
                artworkImageView.layer?.contents = artwork.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? artwork
                artworkImageView.isHidden = false
                artworkPlaceholder.isHidden = true
            } else {
                artworkImageView.image = nil
                artworkImageView.layer?.contents = nil
                artworkImageView.isHidden = true
                artworkPlaceholder.isHidden = false
            }

            trackTitleLabel.stringValue = track.title
            trackTitleLabel.toolTip = track.title

            if let artist = track.artist, !artist.isEmpty {
                artistLabel.stringValue = artist
                artistLabel.toolTip = artist
                artistLabel.isHidden = false
            } else {
                artistLabel.isHidden = true
            }

            sourceIconView.image = sourceIcon
            sourceIconView.isHidden = sourceIcon == nil
            sourceNameLabel.stringValue = sourceName
            sourceButton.toolTip = "Open \(sourceName)"
            sourceButton.setAccessibilityLabel("Open \(sourceName)")

            let skipDisabled = track.prohibitsSkip == true
            prevButton.isEnabled = !skipDisabled
            nextButton.isEnabled = !skipDisabled

            let playTitle = track.playing ? "Pause" : "Play"
            let playSym = track.playing ? "pause.fill" : "play.fill"
            let playCfg = NSImage.SymbolConfiguration(pointSize: 23, weight: .semibold)
            playButton.image = NSImage(systemSymbolName: playSym, accessibilityDescription: playTitle)?
                .withSymbolConfiguration(playCfg)
            playButton.toolTip = playTitle
            playButton.setAccessibilityLabel(playTitle)
            playButton.setAccessibilityIdentifier("media.\(playTitle.lowercased())")

            if track.duration > 0 {
                timelineBox.isHidden = false
                timelineSlider.minValue = 0
                timelineSlider.maxValue = track.duration
                timelineSlider.isEnabled = !skipDisabled
                tickTimeline()
                updateTimelineTimer()
            } else {
                timelineBox.isHidden = true
                stopTimeline()
            }
        } else {
            if activeContainer.superview != nil {
                activeWidthConstraint?.isActive = false
                activeWidthConstraint = nil
                stack.removeArrangedSubview(activeContainer)
                activeContainer.removeFromSuperview()
            }
            if emptyRow.superview == nil {
                stack.insertArrangedSubview(emptyRow, at: 0)
            }
            emptyRow.isHidden = false
            artworkImageView.image = nil
            artworkImageView.layer?.contents = nil
            sourceIconView.image = nil
            stopTimeline()
        }

        if let error, !error.isEmpty {
            errorLabel.stringValue = error
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }
    }

    func stopTimeline() {
        timelineTimer?.invalidate()
        timelineTimer = nil
    }

    private func updateTimelineTimer() {
        guard let track = currentTrack, track.playing, track.duration > 0 else {
            stopTimeline()
            return
        }
        guard timelineTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tickTimeline()
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        timelineTimer = timer
    }

    private func tickTimeline() {
        guard let track = currentTrack, track.duration > 0, !timelineSlider.isDragging else { return }
        let elapsed = track.elapsed(at: Date())
        timelineSlider.doubleValue = elapsed
        updateTimeLabels(elapsed: elapsed, duration: track.duration)
    }

    private func updateTimeLabels(elapsed: Double, duration: Double) {
        let clamped = min(max(0, elapsed), duration)
        elapsedLabel.stringValue = Self.formatTime(clamped)
        remainingLabel.stringValue = "−\(Self.formatTime(duration - clamped))"
        timelineSlider.setAccessibilityValue(Self.formatTime(clamped))
    }

    private static func formatTime(_ seconds: Double) -> String {
        let value = Int(max(0, seconds))
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    @objc private func openSourceTapped() { onOpenSource?() }
    @objc private func previousTapped() { onPrevious?() }
    @objc private func togglePlayTapped() { onTogglePlay?() }
    @objc private func nextTapped() { onNext?() }
}
