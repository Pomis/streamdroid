#if DEBUG
import AppKit
import QuartzCore

final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var start: Double?
    private var first: Double?
    private var times: [Double] = []

    func arm() { lock.lock(); start = CACurrentMediaTime(); first = nil; lock.unlock() }
    func frame() {
        lock.lock()
        let now = CACurrentMediaTime()
        times.append(now)
        if first == nil { first = now }
        lock.unlock()
    }
    var elapsed: Double? {
        lock.lock(); defer { lock.unlock() }
        return first.flatMap { first in start.map { first - $0 } }
    }
    var report: String {
        lock.lock(); defer { lock.unlock() }
        let gaps = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
        guard let last = times.last, gaps.count > 10 else { return "too few frames" }
        return String(format: "fps %.1f, gap median %.1f p95 %.1f max %.1f ms", Double(gaps.count) / (last - times[0]),
                      gaps[gaps.count / 2], gaps[gaps.count * 95 / 100], gaps.last!)
    }
}

/// Debug builds only. Reads commands from a named pipe and plays them through
/// the real event handlers, so the app can be tested without the pointer or
/// the keyboard focus:
///
///     mkfifo /tmp/h && open -g StreamDroid.app --args --open SERIAL --test-pipe /tmp/h
///     echo "tap 0.5 0.5" > /tmp/h
///
/// Positions are fractions of the phone's screen.
@MainActor
enum TestDriver {
    private static var savedClipboard: [NSPasteboardItem] = []

    static func startIfAsked() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--test-pipe"), index + 1 < arguments.count else { return }
        let path = arguments[index + 1]
        Thread {
            // Open for writing too: then the pipe never closes between two
            // writers, and no command is lost.
            guard let pipe = fdopen(open(path, O_RDWR), "r") else { return }
            while let line = readLine(from: pipe) {
                DispatchQueue.main.sync { MainActor.assumeIsolated { run(line) } }
            }
        }.start()
    }

    private nonisolated static func readLine(from file: UnsafeMutablePointer<FILE>) -> String? {
        var buffer: UnsafeMutablePointer<CChar>?
        var size = 0
        defer { free(buffer) }
        guard getline(&buffer, &size, file) > 0, let buffer else { return nil }
        return String(cString: buffer).trimmingCharacters(in: .newlines)
    }

    private static func run(_ line: String) {
        let words = line.split(separator: " ").map(String.init)
        if words[0] == "snap" { return snap(words[1]) }
        guard let controller = NSApp.windows.compactMap({ $0.windowController as? PhoneWindowController }).first,
              let window = controller.window, let screen = window.contentView?.subviews.first as? ScreenView
        else { return NSLog("test: no phone window") }
        let numbers = words.dropFirst().compactMap(Double.init)
        func location(_ x: Double, _ y: Double) -> CGPoint {
            screen.convert(CGPoint(x: x * screen.bounds.width, y: y * screen.bounds.height), to: nil)
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: 1)!
        }
        func wait(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        switch words[0] {
        case "tap":
            screen.mouseDown(with: mouse(.leftMouseDown, location(numbers[0], numbers[1])))
            wait(0.06)
            screen.mouseUp(with: mouse(.leftMouseUp, location(numbers[0], numbers[1])))
        case "drag":
            screen.mouseDown(with: mouse(.leftMouseDown, location(numbers[0], numbers[1])))
            for step in 1...20 {
                wait(0.012)
                let t = Double(step) / 20
                screen.mouseDragged(with: mouse(.leftMouseDragged, location(
                    numbers[0] + (numbers[2] - numbers[0]) * t, numbers[1] + (numbers[3] - numbers[1]) * t)))
            }
            screen.mouseUp(with: mouse(.leftMouseUp, location(numbers[2], numbers[3])))
        case "scroll": // x y dy, a trackpad gesture of 20 small steps
            for step in 0...21 {
                let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                    wheel1: Int32(step == 21 ? 0 : numbers[2] / 20), wheel2: 0, wheel3: 0)!
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: step == 0 ? 1 : step == 21 ? 4 : 2)
                // Without a window the event reports screen coordinates, so aim
                // it at the point the view would have seen.
                let point = location(numbers[0], numbers[1])
                event.location = CGPoint(x: point.x, y: NSScreen.screens[0].frame.height - point.y)
                screen.scrollWheel(with: NSEvent(cgEvent: event)!)
                wait(0.012)
            }
        case "type":
            for character in line.dropFirst(5) {
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: String(character),
                    charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: 200)!
                screen.keyDown(with: event)
                wait(0.05)
            }
        case "latency": // x y, next decode only. For a matched response use scripts/benchmark_mirror.sh.
            let session = controller.session, probe = Probe()
            session.onFrameProbe = { probe.frame() }
            var results: [Double] = []
            for _ in 0..<12 {
                wait(0.7)
                probe.arm()
                screen.mouseDown(with: mouse(.leftMouseDown, location(numbers[0], numbers[1])))
                wait(0.35)
                if let time = probe.elapsed { results.append(time * 1000) }
                // Slide off the control so the touch does nothing.
                screen.mouseDragged(with: mouse(.leftMouseDragged, location(numbers[0], numbers[1] - 0.2)))
                screen.mouseUp(with: mouse(.leftMouseUp, location(numbers[0], numbers[1] - 0.2)))
            }
            session.onFrameProbe = nil
            NSLog("test: next decoded frame after mouse-down (ms) %@", results.sorted().map { String(format: "%.0f", $0) }.joined(separator: " "))
        case "fps": // Decoded frames, including duplicates, during a two-second drag
            let session = controller.session, probe = Probe()
            session.onFrameProbe = { probe.frame() }
            screen.mouseDown(with: mouse(.leftMouseDown, location(0.5, 0.6)))
            for step in 0..<240 {
                screen.mouseDragged(with: mouse(.leftMouseDragged, location(0.5, 0.6 + 0.2 * sin(Double(step) / 15))))
                wait(1.0 / 120)
            }
            screen.mouseUp(with: mouse(.leftMouseUp, location(0.5, 0.6)))
            session.onFrameProbe = nil
            NSLog("test: decoded %@", probe.report)
        case "clip-save":
            savedClipboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
                let copy = NSPasteboardItem()
                for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
                return copy
            }
        case "clip-restore":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(savedClipboard)
            NSLog("test: restored %d clipboard items", savedClipboard.count)
        case "clip-set":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(line.dropFirst(9)), forType: .string)
        case "clip-print":
            NSLog("test: clipboard [%@] key window %d", NSPasteboard.general.string(forType: .string) ?? "none",
                  window.isKeyWindow ? 1 : 0)
        case "edit": // copy: paste: cut: selectAll: from the window's own first responder
            let done = window.firstResponder?.tryToPerform(Selector(words[1]), with: nil) ?? false
            NSLog("test: %@ handled %d by %@", words[1], done ? 1 : 0, "\(type(of: window.firstResponder!))")
        case "menu":
            for item in NSApp.mainMenu?.items.flatMap({ $0.submenu?.items ?? [] }) ?? []
            where !item.keyEquivalent.isEmpty {
                NSLog("test: menu %@ = %@ %@", item.title, item.keyEquivalent, item.action.map(NSStringFromSelector) ?? "-")
            }
        case "drop": // finds the target the way a real drag does
            let pasteboard = NSPasteboard(name: .init("streamdroid.test"))
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: String(line.dropFirst(5))) as NSURL])
            var view = window.contentView?.superview?.hitTest(screen.convert(
                CGPoint(x: screen.bounds.midX, y: screen.bounds.midY), to: nil))
            while let current = view, !current.registeredDraggedTypes.contains(.fileURL) { view = current.superview }
            let drag = FakeDrag(pasteboard)
            let operation = view?.draggingEntered(drag) ?? []
            let done = operation == .copy && view?.performDragOperation(drag) == true
            NSLog("test: drop on %@ accepted %d", view.map { "\(type(of: $0))" } ?? "nothing", done ? 1 : 0)
        case "picture": // a picture file, onto the Mac's clipboard
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([NSImage(contentsOfFile: String(line.dropFirst(8)))!])
            NSLog("test: clipboard types %@", NSPasteboard.general.types?.map(\.rawValue).joined(separator: " ") ?? "")
        case "files": // photos or downloads, in the background
            if let files = controller.files { files.window?.orderFrontRegardless() } else { controller.showFiles() }
            controller.files?.show(words.count > 1 && words[1] == "downloads" ? .downloads : .photos)
        case "files-state":
            guard let files = controller.files else { return NSLog("test: no files window") }
            NSLog("test: files %d folders %d with picture %d of %d visible", files.files.count,
                  files.files.filter(\.isFolder).count,
                  files.files.filter { files.previews.cachedPicture(of: $0) != nil }.count, files.grid.visibleItems().count)
        case "files-pick": // item numbers
            controller.files?.grid.selectionIndexPaths = Set(numbers.map { IndexPath(item: Int($0), section: 0) })
        case "files-do": // open, save or copy
            switch words[1] {
            case "save": controller.files?.saveSelected()
            case "copy": NSLog("test: copy handled %d", controller.files?.grid.tryToPerform(#selector(FilesView.copy(_:)), with: nil) == true ? 1 : 0)
            default: controller.files?.openSelected()
            }
        case "files-drag": // folder, name parts: what happens after a drop. The drop itself needs a real drag.
            guard let files = controller.files else { return NSLog("test: no files window") }
            for file in files.files where words.dropFirst(2).contains(where: { file.name.contains($0) }) {
                let promise = files.promise(file)
                let name = files.filePromiseProvider(promise, fileNameForType: file.type.identifier)
                nonisolated(unsafe) let sent = promise
                files.operationQueue(for: promise).addOperation {
                    files.filePromiseProvider(
                        sent, writePromiseTo: URL(fileURLWithPath: words[1]).appendingPathComponent(name)) {
                        NSLog("test: %@ as %@ %@", name, file.type.identifier, $0.map { "\($0)" } ?? "ok")
                    }
                }
            }
        case "notice":
            NSLog("test: notice [%@] %@", controller.session.notice?.text ?? "none", controller.session.notice?.file?.path ?? "")
        case "narrow": window.setContentSize(window.contentMinSize)
        case "back": screen.rightMouseDown(with: mouse(.rightMouseDown, .zero))
        case "home": controller.session.home()
        case "shot": controller.session.takeScreenshot()
        case "record": controller.session.toggleRecording()
        case "sound": controller.session.toggleSound()
        case "record-sound": controller.session.toggleRecordedSound()
        case "rotate": controller.session.send(.rotate)
        case "send": controller.session.receive(files: [URL(fileURLWithPath: words[1])])
        case "close": window.close()
        case "state":
            NSLog("test: %@ %@ window %@ sound %d recording %d", "\(controller.session.state)",
                  "\(controller.session.videoSize)", "\(window.frame)",
                  controller.session.hasSound ? 1 : 0, controller.session.isRecording ? 1 : 0)
        default: NSLog("test: unknown %@", line)
        }
    }

    /// An app may capture its own windows without a permission. The call is
    /// hidden from the current SDK, so look it up.
    private static func snap(_ folder: String) {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        for window in NSApp.windows where window.isVisible && window.frame.width > 100 {
            guard let image = capture(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue() else { continue }
            let name = window.windowController is PhoneWindowController ? "phone"
                : window.windowController is FilesWindowController ? "files" : "list"
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
        }
    }
}

private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    @MainActor init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to point: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
#endif
