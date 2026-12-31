import AppKit

/// A short-lived drag source for one saved screenshot. Each new capture gets
/// its own view so an in-flight drag always finishes with the original PNG.
final class ScreenshotPreview: NSView, NSDraggingSource {
    private static let border: CGFloat = 3
    private let file: URL
    private let png: Data
    private let image: NSImage
    private var dismissal: Task<Void, Never>?
    private var press: CGPoint?
    private var dragging = false
    private var hovering = false

    init(thumbnail: CGImage, png: Data, file: URL) {
        self.png = png
        self.file = file
        let scale = 144 / CGFloat(max(thumbnail.width, thumbnail.height))
        let size = CGSize(width: CGFloat(thumbnail.width) * scale, height: CGFloat(thumbnail.height) * scale)
        image = NSImage(cgImage: thumbnail, size: size)
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        layer?.shadowOpacity = 0.4
        layer?.shadowRadius = 6
        toolTip = "Drag to copy the screenshot or click to show it in Finder."
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Show screenshot in Finder")
        setAccessibilityHelp(toolTip)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        CGSize(width: image.size.width + 2 * Self.border, height: image.size.height + 2 * Self.border)
    }

    private var imageRect: CGRect { bounds.insetBy(dx: Self.border, dy: Self.border) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    func show(in content: NSView, below notice: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(self)
        let aspect = image.size.width / image.size.height
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            widthAnchor.constraint(equalTo: heightAnchor, multiplier: aspect, constant: 2 * Self.border * (1 - aspect)),
            widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.45),
            heightAnchor.constraint(lessThanOrEqualTo: content.heightAnchor, multiplier: 0.45),
            notice.bottomAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
        ])
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let appear = CABasicAnimation(keyPath: "transform.scale")
            appear.fromValue = 0.85
            appear.toValue = 1
            appear.duration = 0.16
            appear.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(appear, forKey: "appear")
        }
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: "Screenshot saved", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        scheduleDismissal()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        NSBezierPath(roundedRect: imageRect, xRadius: 6, yRadius: 6).addClip()
        image.draw(in: imageRect)
    }

    private func cancelDismissal() {
        dismissal?.cancel()
        layer?.removeAnimation(forKey: "fade")
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview == nil { cancelDismissal() }
    }

    private func scheduleDismissal() {
        cancelDismissal()
        guard !hovering, press == nil, !dragging, superview != nil else { return }
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self else { return }
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1
                fade.toValue = 0
                fade.duration = 0.18
                fade.fillMode = .forwards
                fade.isRemovedOnCompletion = false
                layer?.add(fade, forKey: "fade")
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            removeFromSuperview()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        cancelDismissal()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        scheduleDismissal()
    }

    override func mouseDown(with event: NSEvent) {
        cancelDismissal()
        press = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { reveal() }
        else { scheduleDismissal() }
    }

    private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([file])
        removeFromSuperview()
    }

    override func accessibilityPerformPress() -> Bool {
        reveal()
        return true
    }

    /// One item with two representations. Finder can copy the file, and
    /// editors that accept image data get the full capture, never the thumbnail.
    func dragItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(file.absoluteString, forType: .fileURL)
        item.setData(png, forType: .png)
        return item
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, hypot(event.locationInWindow.x - press.x, event.locationInWindow.y - press.y) >= 3 else { return }
        self.press = nil
        dragging = true
        let item = NSDraggingItem(pasteboardWriter: dragItem())
        item.setDraggingFrame(imageRect, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        dragging = false
        guard operation.isEmpty, let window else { return removeFromSuperview() }
        // AppKit may suppress mouse-exit events during a drag.
        hovering = bounds.contains(convert(window.convertPoint(fromScreen: point), from: nil))
        scheduleDismissal()
    }
}
