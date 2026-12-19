import AppKit

/// Top-left-origin view for smooth vertical scroll documents.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Appearance-aware rounded surface card (updates automatically on Light/Dark/Accent changes).
class RoundedCardView: NSView {
    var cornerRadius: CGFloat {
        didSet { needsDisplay = true }
    }
    var fillColorProvider: () -> NSColor {
        didSet { needsDisplay = true }
    }
    var borderColorProvider: (() -> NSColor?)? {
        didSet { needsDisplay = true }
    }

    init(
        cornerRadius: CGFloat = 10,
        fill: @escaping () -> NSColor = { NSColor.labelColor.withAlphaComponent(0.055) },
        border: (() -> NSColor?)? = nil
    ) {
        self.cornerRadius = cornerRadius
        self.fillColorProvider = fill
        self.borderColorProvider = border
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.cornerRadius = cornerRadius
            layer.masksToBounds = true
            layer.backgroundColor = fillColorProvider().cgColor
            if let borderColor = borderColorProvider?() {
                layer.borderWidth = 1
                layer.borderColor = borderColor.cgColor
            } else {
                layer.borderWidth = 0
                layer.borderColor = nil
            }
        }
    }
}

/// Subtle horizontal divider matching macOS native controls.
final class HairlineDivider: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

/// Discrete or continuous NSSlider that distinguishes live dragging from commit (mouse-up / keyboard / accessibility).
final class CommitSlider: NSSlider {
    var onChange: ((Double) -> Void)?
    var onCommit: ((Double) -> Void)?
    private(set) var isDragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isContinuous = true
        target = self
        action = #selector(sliderAction(_:))
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func sliderAction(_ sender: NSSlider) {
        let eventType = NSApp.currentEvent?.type
        switch eventType {
        case .leftMouseDown, .leftMouseDragged:
            isDragging = true
            onChange?(doubleValue)
        case .leftMouseUp:
            isDragging = false
            onChange?(doubleValue)
            onCommit?(doubleValue)
        default:
            // Keyboard or VoiceOver adjustments have no drag-end event.
            isDragging = false
            onChange?(doubleValue)
            onCommit?(doubleValue)
        }
    }
}

/// Borderless icon-only or text-only button with pointer feedback.
final class FlatButton: NSButton {
    init(title: String = "", symbol: String? = nil, pointSize: CGFloat = 12, weight: NSFont.Weight = .regular, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        self.title = title
        self.font = .systemFont(ofSize: pointSize, weight: weight)
        self.target = target
        self.action = action
        if let symbol {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?.withSymbolConfiguration(cfg)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Grouped settings form section matching macOS System Settings / SwiftUI `.formStyle(.grouped)`.
enum GroupedFormBuilder {
    static func makeSection(title: String? = nil, rows: [NSView], footer: String? = nil) -> NSStackView {
        let section = NSStackView()
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 6
        section.translatesAutoresizingMaskIntoConstraints = false

        if let title, !title.isEmpty {
            let header = NSTextField(labelWithString: title)
            header.font = .systemFont(ofSize: 12, weight: .semibold)
            header.textColor = .secondaryLabelColor
            let headerWrap = NSView()
            headerWrap.translatesAutoresizingMaskIntoConstraints = false
            header.translatesAutoresizingMaskIntoConstraints = false
            headerWrap.addSubview(header)
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 6),
                header.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor, constant: -6),
                header.topAnchor.constraint(equalTo: headerWrap.topAnchor),
                header.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor),
            ])
            section.addArrangedSubview(headerWrap)
        }

        let card = RoundedCardView(
            cornerRadius: 10,
            fill: { NSColor.controlBackgroundColor.withAlphaComponent(0.7) },
            border: { NSColor.separatorColor.withAlphaComponent(0.5) }
        )
        card.translatesAutoresizingMaskIntoConstraints = false

        let cardStack = NSStackView()
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 0
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)
        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: card.topAnchor),
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        for (index, row) in rows.enumerated() {
            if index > 0 {
                let divider = HairlineDivider()
                cardStack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            }
            cardStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }

        section.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true

        if let footer, !footer.isEmpty {
            let footerLabel = NSTextField(wrappingLabelWithString: footer)
            footerLabel.font = .systemFont(ofSize: 11)
            footerLabel.textColor = .secondaryLabelColor
            let footerWrap = NSView()
            footerWrap.translatesAutoresizingMaskIntoConstraints = false
            footerLabel.translatesAutoresizingMaskIntoConstraints = false
            footerWrap.addSubview(footerLabel)
            NSLayoutConstraint.activate([
                footerLabel.leadingAnchor.constraint(equalTo: footerWrap.leadingAnchor, constant: 6),
                footerLabel.trailingAnchor.constraint(equalTo: footerWrap.trailingAnchor, constant: -6),
                footerLabel.topAnchor.constraint(equalTo: footerWrap.topAnchor),
                footerLabel.bottomAnchor.constraint(equalTo: footerWrap.bottomAnchor),
            ])
            section.addArrangedSubview(footerWrap)
            footerWrap.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        }

        return section
    }

    static func makeRow(label: String, control: NSView) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: label)
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        container.addSubview(titleLabel)
        container.addSubview(control)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -12),
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            control.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
            control.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -9),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        return container
    }

    static func makeInfoRow(_ text: String, color: NSColor = .secondaryLabelColor, size: CGFloat = 12, weight: NSFont.Weight = .regular, selectable: Bool = false) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = selectable
        field.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            field.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            field.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
            field.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -9),
        ])
        return container
    }

    static func makeControlRow(_ control: NSView) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            control.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14),
            control.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
            control.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -9),
        ])
        return container
    }

    static func makeScrollDocument(in window: NSWindow) -> (NSScrollView, NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false

        document.addSubview(stack)
        scroll.documentView = document

        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -18),
        ])
        window.contentView = scroll
        return (scroll, stack)
    }
}

/// Closure-backed NSControl action target to avoid boilerplate selectors in dynamically rebuilt forms.
final class ActionTarget: NSObject {
    private let handler: (AnyObject?) -> Void
    init(_ handler: @escaping (AnyObject?) -> Void) {
        self.handler = handler
    }
    @objc func invoke(_ sender: AnyObject?) {
        handler(sender)
    }
}
