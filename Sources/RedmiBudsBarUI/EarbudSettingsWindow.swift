import AppKit
import BudsCore

@MainActor
final class EarbudSettingsWindowController: NSWindowController, NSWindowDelegate {
    private let buds: BudsController
    private let onClose: () -> Void
    private let stack: NSStackView

    private var budsToken: UUID?
    private var targets: [ActionTarget] = []
    private var working = false
    private var findingTask: Task<Void, Never>?
    private var actionResult: String?
    private var failure: String?

    private var busy: Bool { working || buds.changing || buds.updatingFirmware }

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
        Task { await reload() }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        findingTask?.cancel()
        if let budsToken { buds.removeObserver(budsToken) }
    }

    func windowWillClose(_ notification: Notification) {
        findingTask?.cancel()
        findingTask = nil
        onClose()
    }

    private func addSection(_ section: NSStackView) {
        stack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func makePopup(items: [(title: String, tag: Int)], selectedTag: Int, onChange: @escaping (Int) -> Void) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for item in items {
            popup.addItem(withTitle: item.title)
            popup.lastItem?.tag = item.tag
        }
        popup.selectItem(withTag: selectedTag)
        popup.isEnabled = !busy
        let target = ActionTarget { sender in
            guard let pop = sender as? NSPopUpButton, let item = pop.selectedItem else { return }
            onChange(item.tag)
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

        if let settings = buds.earbudSettings {
            for side in EarbudSide.allCases {
                var rows: [NSView] = []
                for kind in EarbudGesture.allCases {
                    if let value = settings.action(kind, side: side) {
                        var items = kind.actions.map { ($0.title, Int($0.rawValue)) }
                        if !kind.actions.contains(where: { $0.rawValue == value }) {
                            items.insert(("Unknown action (\(value))", Int(value)), at: 0)
                        }
                        let popup = makePopup(items: items, selectedTag: Int(value)) { [weak self] tag in
                            if let action = GestureAction(rawValue: UInt8(clamping: tag)) {
                                self?.edit(.assignment(kind, side, action))
                            }
                        }
                        rows.append(GroupedFormBuilder.makeRow(label: kind.title, control: popup))
                    }
                }
                if settings.action(.hold, side: side) == GestureAction.noiseControl.rawValue,
                   let mask = settings.noiseMask(side) {
                    let items: [(String, Int)] = [
                        ("Off + noise cancelling", 3),
                        ("Off + transparency", 5),
                        ("Noise cancelling + transparency", 6),
                        ("All three modes", 7),
                    ]
                    let popup = makePopup(items: items, selectedTag: Int(mask)) { [weak self] tag in
                        self?.edit(.noiseCycle(side, UInt8(clamping: tag)))
                    }
                    rows.append(GroupedFormBuilder.makeRow(label: "Noise cycle", control: popup))
                }
                if !rows.isEmpty {
                    addSection(GroupedFormBuilder.makeSection(title: side.title, rows: rows))
                }
            }

            var behaviorRows: [NSView] = []
            if let value = settings.wearDetection {
                behaviorRows.append(GroupedFormBuilder.makeRow(label: "In-ear detection", control: makeSwitch(isOn: value) { [weak self] in
                    self?.edit(.wearDetection($0))
                }))
            }
            if let value = settings.multipoint {
                behaviorRows.append(GroupedFormBuilder.makeRow(label: "Dual connection", control: makeSwitch(isOn: value) { [weak self] in
                    self?.edit(.multipoint($0))
                }))
            }
            if let value = settings.autoAnswer {
                behaviorRows.append(GroupedFormBuilder.makeRow(label: "Take calls automatically", control: makeSwitch(isOn: value) { [weak self] in
                    self?.edit(.autoAnswer($0))
                }))
            }
            if !behaviorRows.isEmpty {
                addSection(GroupedFormBuilder.makeSection(
                    title: "Behavior",
                    rows: behaviorRows,
                    footer: "Call gestures are handled separately by the earbud firmware. Setting taps or holds to None does not disable call hang-up. A separate hang-up setting has not been identified for this model."
                ))
            }

            var soundRows: [NSView] = []
            for option in EarbudToggle.allCases {
                if let value = settings.boolean(option.rawValue) {
                    soundRows.append(GroupedFormBuilder.makeRow(label: option.title, control: makeSwitch(isOn: value) { [weak self] in
                        self?.edit(.toggle(option, $0))
                    }))
                }
            }
            if let engine = settings.value(0x68), engine.count == 1, engine[0] <= 1 {
                let popup = makePopup(items: [("Xiaomi", 0), ("Dolby Audio", 1)], selectedTag: Int(engine[0])) { [weak self] tag in
                    self?.edit(.audioEngine(UInt8(clamping: tag)))
                }
                soundRows.append(GroupedFormBuilder.makeRow(label: "Dimensional audio engine", control: popup))
            }
            if let mode = settings.spatialMode, let byte = settings.spatialByte {
                let modePopup = makePopup(
                    items: SpatialMode.allCases.map { ($0.title, Int($0.rawValue)) },
                    selectedTag: Int(mode.rawValue)
                ) { [weak self] tag in
                    if let next = SpatialMode(rawValue: UInt8(clamping: tag)) { self?.edit(.spatial(next)) }
                }
                soundRows.append(GroupedFormBuilder.makeRow(label: "Dimensional audio", control: modePopup))

                let prefPopup = makePopup(
                    items: [("Sound quality", 0), ("Low latency", 1)],
                    selectedTag: Int((byte >> 1) & 3)
                ) { [weak self] tag in
                    self?.edit(.spatialPreference(UInt8(clamping: tag)))
                }
                soundRows.append(GroupedFormBuilder.makeRow(label: "Audio preference", control: prefPopup))
            }
            if let value = settings.value(0x36), value.first == 0 || value.first == 1, value.count <= 2 {
                let current = value.first == 0 ? 0 : (value.count == 2 ? Int(value[1]) : 0)
                let scenePopup = makePopup(
                    items: [("Off", 0), ("Standard", 1), ("Music", 2), ("Video", 3), ("Games", 4), ("Audiobooks", 5)],
                    selectedTag: current
                ) { [weak self] tag in
                    self?.edit(.scene(UInt8(clamping: tag)))
                }
                soundRows.append(GroupedFormBuilder.makeRow(label: "Audio scene", control: scenePopup))
            }
            if !soundRows.isEmpty {
                addSection(GroupedFormBuilder.makeSection(title: "Sound", rows: soundRows))
            }

            if let value = settings.value(7), value.count == 1, value != [0xff] {
                var eqRows: [NSView] = []
                let presetPopup = makePopup(
                    items: [("Default", 0), ("Bass", 5), ("Voice", 1), ("Treble", 6), ("Custom", 10)],
                    selectedTag: Int(value[0])
                ) { [weak self] tag in
                    self?.edit(.equalizerPreset(UInt8(clamping: tag)))
                }
                eqRows.append(GroupedFormBuilder.makeRow(label: "Preset", control: presetPopup))

                if value[0] == 10, let eq = settings.equalizer {
                    for band in eq.bands {
                        eqRows.append(makeEqualizerBandRow(band: band, bound: eq.bound))
                    }
                    eqRows.append(GroupedFormBuilder.makeInfoRow("Release a slider to save. Other bands are preserved.", size: 11))
                }
                addSection(GroupedFormBuilder.makeSection(title: "Equalizer", rows: eqRows))
            }
        } else {
            addSection(GroupedFormBuilder.makeSection(rows: [
                GroupedFormBuilder.makeInfoRow("Connect your earbuds to load their settings.")
            ]))
        }

        // Tools section
        var toolRows: [NSView] = [
            GroupedFormBuilder.makeControlRow(makeButton("Ear tip fit test") { [weak self] in
                self?.performAction(.fitTest)
            }),
            GroupedFormBuilder.makeInfoRow("Wear both earbuds and sit somewhere quiet. The test plays a short sound.", size: 11),
            GroupedFormBuilder.makeControlRow(makeButton("Find earbuds…") { [weak self] in
                self?.confirmFindEarbuds()
            }),
            GroupedFormBuilder.makeControlRow(makeButton("Stop sound") { [weak self] in
                self?.findingTask?.cancel()
                self?.performAction(.stopFinding)
            }),
        ]
        if let actionResult {
            toolRows.append(GroupedFormBuilder.makeInfoRow(actionResult))
        }
        toolRows.append(GroupedFormBuilder.makeInfoRow("Rename the earbuds in your system’s Bluetooth settings.", size: 11))
        addSection(GroupedFormBuilder.makeSection(title: "Tools", rows: toolRows))

        if let failure {
            addSection(GroupedFormBuilder.makeSection(rows: [
                GroupedFormBuilder.makeInfoRow(failure, color: .systemOrange, size: 12)
            ]))
        }

        // Refresh row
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
            Task { await self.reload() }
        }
        refreshBtn.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refreshBtn.imagePosition = .imageLeading
        refreshRow.addArrangedSubview(refreshBtn)
        addSection(GroupedFormBuilder.makeSection(rows: [GroupedFormBuilder.makeControlRow(refreshRow)]))
    }

    private func makeEqualizerBandRow(band: EqualizerBand, bound: Int) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let freqLabel = NSTextField(labelWithString: "\(band.frequency) Hz")
        freqLabel.font = .systemFont(ofSize: 12)
        let dbLabel = NSTextField(labelWithString: "\(band.gain) dB")
        dbLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        dbLabel.textColor = .secondaryLabelColor
        let sp = NSView(); sp.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [freqLabel, sp, dbLabel])
        header.orientation = .horizontal

        let slider = CommitSlider()
        slider.minValue = Double(-bound)
        slider.maxValue = Double(bound)
        slider.doubleValue = Double(band.gain)
        slider.isEnabled = !busy
        slider.onChange = { val in
            dbLabel.stringValue = "\(Int(val.rounded())) dB"
        }
        slider.onCommit = { [weak self] val in
            self?.edit(.equalizerBand(band.frequency, Int(val.rounded())))
        }

        let col = NSStackView(views: [header, slider])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4
        col.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(col)
        NSLayoutConstraint.activate([
            col.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            col.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            col.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            col.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            header.widthAnchor.constraint(equalTo: col.widthAnchor),
            slider.widthAnchor.constraint(equalTo: col.widthAnchor),
        ])
        return container
    }

    private func confirmFindEarbuds() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Play find sound?"
        alert.informativeText = "Take both earbuds out of your ears. They will play a loud sound. Keep this app open; it requests Stop sound after 30 seconds. You can stop it sooner using Stop sound."
        alert.addButton(withTitle: "Play sound")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.performAction(.find(3))
            }
        }
    }

    private func reload() async {
        guard !busy else { return }
        working = true; failure = nil; rebuild()
        defer { working = false; rebuild() }
        do { try await buds.readEarbudSettings() }
        catch { failure = error.localizedDescription }
    }

    private func performAction(_ requested: EarbudAction) {
        guard !busy else { return }
        working = true; failure = nil; rebuild()
        Task { @MainActor in
            defer { working = false; rebuild() }
            do {
                actionResult = try await buds.performEarbudAction(requested)
                if case .find = requested {
                    findingTask?.cancel()
                    findingTask = Task { @MainActor in
                        do {
                            try await Task.sleep(for: .seconds(30))
                            for _ in 0..<10 {
                                if !self.busy { break }
                                try await Task.sleep(for: .milliseconds(500))
                            }
                            try Task.checkCancellation()
                            self.actionResult = try await self.buds.performEarbudAction(.stopFinding)
                            self.rebuild()
                        } catch is CancellationError {}
                        catch {
                            self.failure = error.localizedDescription
                            self.rebuild()
                        }
                    }
                } else if case .stopFinding = requested {
                    findingTask?.cancel(); findingTask = nil
                }
            } catch { failure = error.localizedDescription }
        }
    }

    private func edit(_ change: EarbudEdit) {
        guard !busy else { return }
        working = true; failure = nil; rebuild()
        Task { @MainActor in
            defer { working = false; rebuild() }
            do { try await buds.editEarbudSetting(change) }
            catch { failure = error.localizedDescription }
        }
    }
}
