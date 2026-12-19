import AppKit
import BudsCore

@MainActor
final class HuaweiSettingsWindowController: NSWindowController, NSWindowDelegate {
    private let buds: BudsController
    private let onClose: () -> Void
    private let stack: NSStackView

    private var budsToken: UUID?
    private var targets: [ActionTarget] = []
    private var working = false
    private var failure: String?
    private var eqEditorSheet: HuaweiEQEditorSheetController?

    private var busy: Bool { working || buds.changing || !buds.connected }

    init(buds: BudsController, onClose: @escaping () -> Void) {
        self.buds = buds
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Earbud settings"
        window.isReleasedWhenClosed = false
        let (_, formStack) = GroupedFormBuilder.makeScrollDocument(in: window)
        self.stack = formStack

        super.init(window: window)
        window.delegate = self
        window.center()

        budsToken = buds.addObserver { [weak self] in self?.rebuild() }
        rebuild()
        Task { await load() }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let budsToken { buds.removeObserver(budsToken) }
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }

    private func addSection(_ section: NSStackView) {
        stack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func makePopup(options: [HuaweiOption], selected: UInt8, onChange: @escaping (UInt8) -> Void) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in options {
            popup.addItem(withTitle: option.title)
            popup.lastItem?.tag = Int(option.id)
        }
        popup.selectItem(withTag: Int(selected))
        popup.isEnabled = !busy
        let target = ActionTarget { sender in
            guard let pop = sender as? NSPopUpButton, let item = pop.selectedItem else { return }
            onChange(UInt8(clamping: item.tag))
        }
        targets.append(target)
        popup.target = target
        popup.action = #selector(ActionTarget.invoke(_:))
        return popup
    }

    private func makeSwitch(isOn: Bool, onChange: @escaping (Bool) -> Void) -> NSSwitch {
        let toggle = NSSwitch()
        toggle.state = isOn ? .on : .off
        toggle.isEnabled = !busy
        let target = ActionTarget { sender in
            guard let sw = sender as? NSSwitch else { return }
            onChange(sw.state == .on)
        }
        targets.append(target)
        toggle.target = target
        toggle.action = #selector(ActionTarget.invoke(_:))
        return toggle
    }

    private func makeButton(_ title: String, action: @escaping () -> Void) -> NSButton {
        let target = ActionTarget { _ in action() }
        targets.append(target)
        let btn = NSButton(title: title, target: target, action: #selector(ActionTarget.invoke(_:)))
        btn.bezelStyle = .rounded
        btn.isEnabled = !busy
        return btn
    }

    private func rebuild() {
        for sub in stack.arrangedSubviews {
            stack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        targets.removeAll()

        var headerRows: [NSView] = [
            GroupedFormBuilder.makeInfoRow("HUAWEI FreeBuds SE 4 ANC", color: .labelColor, size: 14, weight: .semibold)
        ]
        if !buds.firmware.isEmpty {
            let fw = NSTextField(labelWithString: buds.firmware)
            fw.textColor = .secondaryLabelColor
            headerRows.append(GroupedFormBuilder.makeRow(label: "Firmware", control: fw))
        }
        addSection(GroupedFormBuilder.makeSection(rows: headerRows))

        for side in [UInt8(1), 2] {
            var rows: [NSView] = []
            for feature in [HuaweiFeature.doubleTap, .tripleTap, .longTap] {
                if let value = buds.huaweiSettings.value(feature, side: side) {
                    let popup = makePopup(options: buds.huaweiSettings.options(feature, side: side), selected: value) { [weak self] next in
                        self?.edit(feature, side: side, value: next)
                    }
                    rows.append(GroupedFormBuilder.makeRow(label: feature.title, control: popup))
                }
            }
            if !rows.isEmpty {
                addSection(GroupedFormBuilder.makeSection(title: side == 1 ? "Left earbud" : "Right earbud", rows: rows))
            }
        }

        if [UInt8(1), 2].contains(where: { buds.huaweiSettings.value(.longTap, side: $0) == 10 }),
           let cycleValue = buds.huaweiSettings.value(.noiseCycle, side: 1) {
            let popup = makePopup(options: buds.huaweiSettings.options(.noiseCycle, side: 1), selected: cycleValue) { [weak self] next in
                self?.edit(.noiseCycle, side: 1, value: next)
            }
            addSection(GroupedFormBuilder.makeSection(
                title: "Noise mode cycling",
                rows: [GroupedFormBuilder.makeRow(label: HuaweiFeature.noiseCycle.title, control: popup)],
                footer: "This setting is shared by both earbuds when Touch and hold is set to Cycle noise modes."
            ))
        }

        if let enabled = buds.huaweiSettings.callGestures {
            addSection(GroupedFormBuilder.makeSection(
                rows: [GroupedFormBuilder.makeRow(label: "Double-tap call controls", control: makeSwitch(isOn: enabled) { [weak self] on in
                    self?.edit(.doubleTap, side: 4, value: on ? 0 : 255)
                })],
                footer: "Controls the firmware’s separate double-tap call setting. This is independent of media gestures. Actual call behavior still needs testing."
            ))
        }

        var soundRows: [NSView] = []
        if let preset = buds.huaweiSettings.equalizerPreset {
            let popup = makePopup(options: buds.huaweiSettings.options(.eq), selected: preset) { [weak self] next in
                self?.edit(.eq, value: next)
            }
            soundRows.append(GroupedFormBuilder.makeRow(label: "Equalizer", control: popup))

            if buds.huaweiSettings.supportsCustomEQ {
                if (100...102).contains(preset) {
                    soundRows.append(GroupedFormBuilder.makeControlRow(makeButton("Edit custom EQ…") { [weak self] in
                        self?.presentEQEditor(presetID: preset)
                    }))
                }
                if let id = (UInt8(100)...102).first(where: { candidate in
                    buds.huaweiSettings.customPresets?.contains(where: { $0.id == candidate }) == false
                }) {
                    soundRows.append(GroupedFormBuilder.makeControlRow(makeButton("New custom EQ…") { [weak self] in
                        self?.presentEQEditor(presetID: id)
                    }))
                }
            }
        }
        if let value = buds.huaweiSettings.lowLatency {
            soundRows.append(GroupedFormBuilder.makeRow(label: "Low latency", control: makeSwitch(isOn: value) { [weak self] on in
                self?.edit(.latency, value: on ? 1 : 0)
            }))
        }
        if let value = buds.huaweiSettings.windReduction {
            soundRows.append(GroupedFormBuilder.makeRow(label: "Wind noise reduction", control: makeSwitch(isOn: value) { [weak self] on in
                self?.edit(.wind, value: on ? 1 : 0)
            }))
        }
        if !soundRows.isEmpty {
            addSection(GroupedFormBuilder.makeSection(title: "Sound", rows: soundRows))
        }

        var footerRows: [NSView] = [
            GroupedFormBuilder.makeInfoRow("Only settings reported by these earbuds are shown. Rename them in Bluetooth settings and use Huawei Audio Connect for firmware updates.", size: 11),
            GroupedFormBuilder.makeInfoRow("Single-tap and swipe assignments, in-ear detection, dual connection, fit tests and find sounds are not available in this Huawei integration.", size: 11),
        ]
        if let failure {
            footerRows.append(GroupedFormBuilder.makeInfoRow(failure, color: .systemOrange, size: 12))
        }
        let refreshRow = NSStackView()
        refreshRow.orientation = .horizontal
        refreshRow.alignment = .centerY
        refreshRow.spacing = 8
        if working {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            refreshRow.addArrangedSubview(spinner)
        }
        let refreshBtn = makeButton("Refresh settings") { [weak self] in
            guard let self else { return }
            Task { await self.load() }
        }
        refreshBtn.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refreshBtn.imagePosition = .imageLeading
        refreshRow.addArrangedSubview(refreshBtn)
        footerRows.append(GroupedFormBuilder.makeControlRow(refreshRow))
        addSection(GroupedFormBuilder.makeSection(rows: footerRows))
    }

    private func presentEQEditor(presetID: UInt8) {
        guard let parentWindow = window else { return }
        let sheet = HuaweiEQEditorSheetController(buds: buds, presetID: presetID) { [weak self] in
            guard let self, let sheetWindow = self.eqEditorSheet?.window else { return }
            parentWindow.endSheet(sheetWindow)
            self.eqEditorSheet = nil
            self.rebuild()
        }
        eqEditorSheet = sheet
        if let sheetWindow = sheet.window {
            parentWindow.beginSheet(sheetWindow)
        }
    }

    private func load() async {
        guard !working else { return }
        working = true; failure = nil; rebuild()
        defer { working = false; rebuild() }
        do { try await buds.readHuaweiSettings() }
        catch { failure = error.localizedDescription }
    }

    private func edit(_ feature: HuaweiFeature, side: UInt8 = 1, value: UInt8) {
        guard !busy else { return }
        working = true; failure = nil; rebuild()
        Task { @MainActor in
            defer { working = false; rebuild() }
            do { try await buds.editHuaweiSetting(feature, side: side, value: value) }
            catch { failure = error.localizedDescription }
        }
    }
}

@MainActor
private final class HuaweiEQEditorSheetController: NSWindowController {
    private let buds: BudsController
    private let presetID: UInt8
    private let existing: Bool
    private let onDismiss: () -> Void

    private let nameField = NSTextField(string: "")
    private var gains: [Double]
    private var sliders: [NSSlider] = []
    private var valueLabels: [NSTextField] = []
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var deleteButton: NSButton?
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private var working = false

    init(buds: BudsController, presetID: UInt8, onDismiss: @escaping () -> Void) {
        self.buds = buds
        self.presetID = presetID
        self.onDismiss = onDismiss
        let preset = buds.huaweiSettings.customPresets?.first { $0.id == presetID }
        self.existing = preset != nil
        self.gains = (preset?.gains ?? Array(repeating: 0, count: 10)).map { Double($0) / 10.0 }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 510, height: 460),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        super.init(window: window)

        nameField.stringValue = preset?.name ?? "Custom"
        nameField.placeholderString = "Preset name"

        buildUI(in: window)
        updateEnabledState()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI(in window: NSWindow) {
        let root = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
            root.widthAnchor.constraint(equalToConstant: 510),
        ])

        let title = NSTextField(labelWithString: "Custom equalizer")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        stack.addArrangedSubview(title)

        stack.addArrangedSubview(nameField)
        nameField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let note = NSTextField(labelWithString: "Ten bands from bass to treble, −6 to +6 dB.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        stack.addArrangedSubview(note)

        for band in 0..<10 {
            let lbl = NSTextField(labelWithString: "Band \(band + 1)")
            lbl.font = .systemFont(ofSize: 11)
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.widthAnchor.constraint(equalToConstant: 60).isActive = true

            let slider = NSSlider(value: gains[band], minValue: -6, maxValue: 6, target: self, action: #selector(bandChanged(_:)))
            slider.tag = band
            slider.isContinuous = true
            slider.setAccessibilityLabel("Band \(band + 1)")

            let val = NSTextField(labelWithString: String(format: "%+.1f dB", gains[band]))
            val.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            val.alignment = .right
            val.translatesAutoresizingMaskIntoConstraints = false
            val.widthAnchor.constraint(equalToConstant: 65).isActive = true

            sliders.append(slider)
            valueLabels.append(val)

            let row = NSStackView(views: [lbl, slider, val])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemOrange
        errorLabel.isHidden = true
        stack.addArrangedSubview(errorLabel)
        errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true

        cancelButton.target = self; cancelButton.action = #selector(cancelTapped)
        cancelButton.keyEquivalent = "\u{1b}"
        saveButton.target = self; saveButton.action = #selector(saveTapped)
        saveButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var footerViews: [NSView] = []
        if existing {
            let del = NSButton(title: "Delete preset", target: self, action: #selector(deleteTapped))
            del.contentTintColor = .systemRed
            deleteButton = del
            footerViews.append(del)
        }
        footerViews.append(contentsOf: [spacer, spinner, cancelButton, saveButton])

        let buttonRow = NSStackView(views: footerViews)
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        stack.addArrangedSubview(buttonRow)
        buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 510, height: root.fittingSize.height)).size
        window.setFrame(NSRect(origin: .zero, size: size), display: false)
    }

    private func updateEnabledState() {
        let enabled = !working && !buds.changing && buds.connected
        nameField.isEnabled = enabled
        for slider in sliders { slider.isEnabled = enabled }
        deleteButton?.isEnabled = enabled
        cancelButton.isEnabled = !working
        saveButton.isEnabled = enabled
        spinner.isHidden = !working
        if working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    @objc private func bandChanged(_ sender: NSSlider) {
        let band = sender.tag
        guard gains.indices.contains(band) else { return }
        let snapped = (sender.doubleValue * 10).rounded() / 10.0
        gains[band] = snapped
        sender.doubleValue = snapped
        valueLabels[band].stringValue = String(format: "%+.1f dB", snapped)
    }

    @objc private func cancelTapped() {
        guard !working else { return }
        onDismiss()
    }

    @objc private func saveTapped() { save(delete: false) }
    @objc private func deleteTapped() { save(delete: true) }

    private func save(delete: Bool) {
        guard !working else { return }
        working = true
        errorLabel.stringValue = ""
        errorLabel.isHidden = true
        updateEnabledState()
        Task { @MainActor in
            defer {
                working = false
                updateEnabledState()
            }
            do {
                let saved = delete ? buds.huaweiSettings.customPresets?.first { $0.id == presetID } : nil
                let savedName = saved?.name ?? nameField.stringValue
                let savedGains = saved?.gains ?? gains.map { Int(($0 * 10).rounded()) }
                try await buds.saveHuaweiEQ(id: presetID, name: savedName, gains: savedGains, delete: delete)
                onDismiss()
            } catch {
                errorLabel.stringValue = error.localizedDescription
                errorLabel.isHidden = false
            }
        }
    }
}
