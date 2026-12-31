import AppKit
import AVFoundation
import MediaAccessibility
import os

/// The phone's screen. Draws the frames and turns Mac input into touches.
final class ScreenView: NSView, NSMenuItemValidation {
    private let video = AVSampleBufferDisplayLayer()
    private let shutter = CALayer()
    private let session: PhoneSession

    /// Where each virtual finger is, in video pixels.
    private var fingers: [Finger: CGPoint] = [:]
    var activeTouchCount: Int { fingers.count }
    private var pinchRadius: CGFloat = 0
    private var pinchCentre = CGPoint.zero
    private var optionPinch = false

    init(session: PhoneSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        video.videoGravity = .resizeAspect
        layer?.addSublayer(video)
        shutter.opacity = 0
        shutter.backgroundColor = NSColor.white.cgColor
        layer?.addSublayer(shutter)
        registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map {
            NSPasteboard.PasteboardType($0)
        })

        session.onInputReset = { [weak self] in self?.liftFingers() }

        // Keep rendering on the reader thread. Serialize access even if a
        // reconnect overlaps the final callback of the previous decoder.
        let output = OSAllocatedUnfairLock(uncheckedState: video.sampleBufferRenderer)
        session.onFrame = { [weak session] image in
            guard let sample = Self.sample(image) else { return }
            output.withLockUnchecked { renderer in
                if renderer.status == .failed {
                    renderer.flush()
                    DispatchQueue.main.async { [weak session] in session?.send(.resetVideo) }
                }
                renderer.enqueue(sample)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private nonisolated static func sample(_ image: CVPixelBuffer) -> CMSampleBuffer? {
        guard let format = try? CMVideoFormatDescription(imageBuffer: image) else { return nil }
        let timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMClock.hostTimeClock.time, decodeTimeStamp: .invalid)
        let sample = try? CMSampleBuffer(
            imageBuffer: image, formatDescription: format, sampleTiming: timing)
        sample?.setAttachment(kCMSampleAttachmentKey_DisplayImmediately)
        return sample
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = bounds
        shutter.frame = bounds
        CATransaction.commit()
    }

    /// Acknowledge the key press immediately, even over a slow Wi-Fi link.
    /// The flash is local to the Mac and never part of a capture or recording.
    func flash() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !MADimFlashingLightsEnabled(),
              shutter.animation(forKey: "flash") == nil else { return }
        let flash = CABasicAnimation(keyPath: "opacity")
        flash.fromValue = 0.65
        flash.toValue = 0
        flash.duration = 0.22
        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shutter.add(flash, forKey: "flash")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    // The first click on a window in the background reaches the phone too.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Fingers

    private var size: CGSize { session.videoSize }
    private var pixelsPerPoint: CGFloat { bounds.width > 0 ? size.width / bounds.width : 1 }

    private func pixel(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x * pixelsPerPoint, y: point.y * pixelsPerPoint)
    }

    private func clamp(_ point: CGPoint, inset: CGFloat = 0) -> CGPoint {
        CGPoint(x: max(inset, min(size.width - 1 - inset, point.x)),
                y: max(inset, min(size.height - 1 - inset, point.y)))
    }

    private func touch(_ action: TouchAction, _ finger: Finger, _ point: CGPoint) {
        guard size.width > 0, session.state == .live else { return }
        let point = clamp(point)
        fingers[finger] = action == .up ? nil : point
        session.send(.touch(action, finger: finger, at: point, in: size))
    }

    func liftFingers() {
        for finger in [Finger.second, .first] {
            if let point = fingers[finger] { touch(.up, finger, point) }
        }
        fingers.removeAll()
        pinchRadius = 0
        optionPinch = false
    }

    private func mirrored(_ point: CGPoint) -> CGPoint {
        CGPoint(x: size.width - point.x, y: size.height - point.y)
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        liftFingers()
        touch(.down, .first, pixel(event))
        // Option adds a second finger, mirrored through the middle.
        optionPinch = event.modifierFlags.contains(.option)
        if optionPinch { touch(.down, .second, mirrored(pixel(event))) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard fingers[.first] != nil else { return }
        touch(.move, .first, pixel(event))
        if optionPinch { touch(.move, .second, mirrored(pixel(event))) }
    }

    override func mouseUp(with event: NSEvent) {
        guard fingers[.first] != nil, pinchRadius == 0 else { return }
        if optionPinch { touch(.up, .second, mirrored(pixel(event))) }
        touch(.up, .first, pixel(event))
        optionPinch = false
    }

    override func rightMouseDown(with event: NSEvent) { session.back() }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { session.home() } }

    // MARK: Trackpad

    /// A two-finger scroll becomes one finger on the glass, so lists follow it
    /// exactly and the phone does its own fling at the end.
    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else {
            session.send(.scroll(at: clamp(pixel(event)), in: size,
                                 x: event.scrollingDeltaX, y: event.scrollingDeltaY))
            return
        }
        // The Mac's momentum would add a second fling to the phone's own.
        guard event.momentumPhase.isEmpty, pinchRadius == 0 else { return }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return liftFingers() }
        guard event.phase.contains(.began) || event.phase.contains(.changed),
              event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
        if event.phase.contains(.began) {
            liftFingers()
            // Away from the edges, where the phone has its own gestures.
            touch(.down, .first, clamp(pixel(event), inset: size.width * 0.07))
        }
        guard let from = fingers[.first] else { return }
        let to = CGPoint(x: from.x + event.scrollingDeltaX * pixelsPerPoint,
                         y: from.y + event.scrollingDeltaY * pixelsPerPoint)
        touch(.move, .first, to)
        // At the edge of the glass, lift. The next movement starts again under
        // the pointer, like a real thumb.
        if clamp(to) != to { liftFingers() }
    }

    override func magnify(with event: NSEvent) {
        if event.phase.contains(.began) {
            liftFingers()
            pinchCentre = clamp(pixel(event), inset: size.width * 0.2)
            pinchRadius = size.width * 0.15
            touch(.down, .first, CGPoint(x: pinchCentre.x - pinchRadius, y: pinchCentre.y))
            touch(.down, .second, CGPoint(x: pinchCentre.x + pinchRadius, y: pinchCentre.y))
        } else if event.phase.contains(.changed), pinchRadius > 0 {
            pinchRadius = max(size.width * 0.02, pinchRadius * (1 + event.magnification))
            touch(.move, .first, CGPoint(x: pinchCentre.x - pinchRadius, y: pinchCentre.y))
            touch(.move, .second, CGPoint(x: pinchCentre.x + pinchRadius, y: pinchCentre.y))
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            liftFingers()
            pinchRadius = 0
        }
    }

    // MARK: Keyboard

    private static let keys: [UInt16: Int32] = [
        36: 66, 76: 66, 48: 61, 51: 67, 117: 112, 53: 111, // return, enter, tab, delete, escape
        123: 21, 124: 22, 125: 20, 126: 19, 115: 122, 119: 123, 116: 92, 121: 93,
    ]

    private func meta(_ event: NSEvent) -> Int32 {
        let flags = event.modifierFlags
        return (flags.contains(.shift) ? 0x41 : 0) | (flags.contains(.option) ? 0x12 : 0)
            | (flags.contains(.control) ? 0x3000 : 0)
    }

    private static let control: Int32 = 0x3000

    private func letterCode(_ character: Character?) -> Int32? {
        guard let value = character?.asciiValue, (97...122).contains(value) else { return nil }
        return Int32(value) - 97 + 29
    }

    override func keyDown(with event: NSEvent) {
        if let code = Self.keys[event.keyCode] {
            session.typing.press(.key(.down, code: code, repeats: event.isARepeat ? 1 : 0, meta: meta(event)))
        } else if event.modifierFlags.contains(.control) {
            if let code = letterCode(event.charactersIgnoringModifiers?.lowercased().first) {
                session.press(code, meta: meta(event))
            }
        } else if !event.modifierFlags.contains(.command), let text = event.characters, !text.isEmpty,
                  !text.unicodeScalars.contains(where: { (0xf700...0xf8ff).contains($0.value) }) {
            session.typing.type(text)
        }
    }

    override func keyUp(with event: NSEvent) {
        if let code = Self.keys[event.keyCode] { session.typing.press(.key(.up, code: code, meta: meta(event))) }
    }

    // The Edit menu, acting on the phone's text field.
    @objc func copy(_ sender: Any?) { session.copy(cut: false) }
    @objc func cut(_ sender: Any?) { session.copy(cut: true) }
    @objc override func selectAll(_ sender: Any?) { session.press(29, meta: Self.control) }
    @objc func undo(_ sender: Any?) { session.press(54, meta: Self.control) }
    @objc func redo(_ sender: Any?) { session.press(54, meta: Self.control | 0x41) }
    @objc func paste(_ sender: Any?) {
        let files = Self.files(on: .general)
        if !files.isEmpty {
            session.receive(files: files)
        } else if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            session.send(.setClipboard(text, paste: true))
        } else if let picture = Self.picture(on: .general) {
            session.receive(picture: picture)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { session.state == .live }

    // MARK: Dropped files

    private static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL] ?? []
    }

    private static func picture(on pasteboard: NSPasteboard) -> Data? {
        pasteboard.data(forType: .png) ?? NSImage(pasteboard: pasteboard)?.tiffRepresentation
            .flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])
    }

    private func highlight(_ on: Bool) {
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.borderWidth = on ? 4 : 0
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard session.state == .live else { return [] }
        // A cancelled drag back onto the same phone should not upload the screenshot.
        if let source = sender.draggingSource as? NSView, source.window === window { return [] }
        highlight(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlight(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlight(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlight(false)
        let files = Self.files(on: sender.draggingPasteboard)
        if !files.isEmpty {
            session.receive(files: files)
            return true
        }
        // Photos, Mail and browsers write the file only after the drop.
        let promises = sender.draggingPasteboard
            .readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard !promises.isEmpty else { return false }
        for promise in promises {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("streamdroid-\(UUID().uuidString)", isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil
            else { continue }
            promise.receivePromisedFiles(atDestination: folder, operationQueue: .main) { [session] file, error in
                MainActor.assumeIsolated {
                    if error == nil {
                        session.receive(files: [file], cleanupDirectory: folder)
                    } else {
                        try? FileManager.default.removeItem(at: folder)
                    }
                }
            }
        }
        return true
    }
}
