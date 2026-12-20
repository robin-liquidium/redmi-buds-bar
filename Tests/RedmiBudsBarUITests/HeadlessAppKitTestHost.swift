import AppKit
import Foundation
import QuartzCore
import XCTest

/// Standardized offscreen AppKit test host for fast, non-blocking headless UI tests.
@MainActor
final class HeadlessWindowHost {
    let window: NSWindow
    let rootView: NSView
    private let ownedWindow: Bool
    private let retainedViewController: NSViewController?

    init(
        viewController: NSViewController,
        size: NSSize,
        appearance: NSAppearance.Name = .aqua
    ) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = viewController
        self.window = window
        self.rootView = viewController.view
        self.ownedWindow = true
        self.retainedViewController = viewController
        layout()
        fitToFittingSize(width: size.width)
    }

    init(
        existingWindow: NSWindow,
        appearance: NSAppearance.Name = .aqua
    ) throws {
        _ = NSApplication.shared
        existingWindow.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        existingWindow.appearance = NSAppearance(named: appearance)
        self.window = existingWindow
        self.rootView = try XCTUnwrap(existingWindow.contentView)
        self.ownedWindow = false
        self.retainedViewController = nil
        layout()
    }

    deinit {
        MainActor.assumeIsolated {
            close()
        }
    }

    func close() {
        window.orderOut(nil)
        if ownedWindow {
            window.contentViewController = nil
        }
    }

    func setAppearance(_ appearance: NSAppearance.Name) {
        window.appearance = NSAppearance(named: appearance)
        layout()
    }

    func fitToFittingSize(width: CGFloat) {
        layout()
        let fitting = rootView.fittingSize
        let height = max(120, ceil(fitting.height))
        window.setContentSize(NSSize(width: width, height: height))
        layout()
    }

    func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.layoutIfNeeded()
        rootView.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    func assertLayoutInvariants(
        tolerance: CGFloat = 1.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        layout()
        let rootBounds = rootView.bounds
        XCTAssertGreaterThan(rootBounds.width, 0, file: file, line: line)
        XCTAssertGreaterThan(rootBounds.height, 0, file: file, line: line)

        func walk(_ view: NSView, insideClipView: Bool) {
            guard !view.isHidden else { return }
            let frame = view.frame
            XCTAssertTrue(
                frame.origin.x.isFinite && frame.origin.y.isFinite && frame.size.width.isFinite && frame.size.height.isFinite,
                "View \(type(of: view)) has non-finite frame \(frame)",
                file: file,
                line: line
            )
            XCTAssertTrue(
                frame.size.width >= 0 && frame.size.height >= 0,
                "View \(type(of: view)) has negative size \(frame.size)",
                file: file,
                line: line
            )

            if !insideClipView && view !== rootView && frame.size.width > 0 && frame.size.height > 0 {
                let rectInRoot = view.convert(view.bounds, to: rootView)
                XCTAssertGreaterThanOrEqual(rectInRoot.minX, rootBounds.minX - tolerance, "View \(type(of: view)) overflows left", file: file, line: line)
                XCTAssertLessThanOrEqual(rectInRoot.maxX, rootBounds.maxX + tolerance, "View \(type(of: view)) overflows right", file: file, line: line)
                XCTAssertGreaterThanOrEqual(rectInRoot.minY, rootBounds.minY - tolerance, "View \(type(of: view)) overflows bottom", file: file, line: line)
                XCTAssertLessThanOrEqual(rectInRoot.maxY, rootBounds.maxY + tolerance, "View \(type(of: view)) overflows top", file: file, line: line)
            }

            let nextInsideClip = insideClipView || (view is NSClipView)
            for sub in view.subviews {
                walk(sub, insideClipView: nextInsideClip)
            }
        }

        walk(rootView, insideClipView: false)
    }

    @discardableResult
    func renderOffscreenSnapshot(
        named name: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSBitmapImageRep {
        layout()
        let bounds = rootView.bounds
        XCTAssertGreaterThan(bounds.width, 0, file: file, line: line)
        XCTAssertGreaterThan(bounds.height, 0, file: file, line: line)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let rep = try XCTUnwrap(rootView.bitmapImageRepForCachingDisplay(in: bounds), file: file, line: line)
        rep.size = bounds.size
        rootView.cacheDisplay(in: bounds, to: rep)

        let normalized = rep.converting(to: .sRGB, renderingIntent: .default) ?? rep
        let pngData = try XCTUnwrap(normalized.representation(using: .png, properties: [:]), file: file, line: line)
        XCTAssertGreaterThan(pngData.count, 256, "Rendered snapshot PNG should be non-trivial", file: file, line: line)

        if let name,
           let rawDir = ProcessInfo.processInfo.environment["HEADLESS_SNAPSHOT_DIR"],
           !rawDir.isEmpty {
            let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try pngData.write(to: dirURL.appendingPathComponent("\(name).png"), options: .atomic)
        }
        return normalized
    }

    func allSubviews() -> [NSView] {
        var result: [NSView] = []
        func collect(_ view: NSView) {
            result.append(view)
            for sub in view.subviews { collect(sub) }
        }
        collect(rootView)
        return result
    }

    func findButton(title: String) -> NSButton? {
        allSubviews().compactMap { $0 as? NSButton }.first { $0.title == title }
    }

    func findLabel(containing substring: String) -> NSTextField? {
        allSubviews().compactMap { $0 as? NSTextField }.first { $0.stringValue.contains(substring) }
    }
}
