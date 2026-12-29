import AppKit
import CoreImage
import os

@main @MainActor
struct Foldables {
    static func main() async {
        do { try await run() }
        catch {
            print("Fold test stopped: \(error)")
            exit(1)
        }
    }

    private static func run() async throws {
        _ = NSApplication.shared
        let suite = "dev.pomisoft.fold-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try windows(defaults)
        if let serial = CommandLine.arguments.dropFirst().first {
            precondition(serial.wholeMatch(of: /emulator-[0-9]+/) != nil)
            try await mirror(serial, defaults: defaults)
        }
    }

    private static func windows(_ defaults: UserDefaults) throws {
        let device = Device(serial: "fold-test", state: .ready, name: "Fold")
        let decoder = VideoDecoder()
        let frames = OSAllocatedUnfairLock(initialState: [CGSize]())
        decoder.onFrame = { pixel in
            let size = CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
            frames.withLock { $0.append(size) }
        }
        let fold = ["968x2376", "1856x2160", "2160x1856", "1856x2160", "968x2376"]
        let flip = ["1080x2640", "2640x1080", "720x748", "1080x2640"]
        var saved: [String: CGRect] = [:]
        var n = 0
        for path in [fold, flip, fold, flip] {
            let controller = PhoneWindowController(device: device, defaults: defaults) {}
            let win = controller.window!
            for name in path {
                let frame = try Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent(name + ".h264"))
                decoder.configure(frame)
                decoder.decode(frame, pts: Int64(n) * 33333, isKey: true)
                n += 1
                let size = frames.withLock { [n] values in
                    precondition(values.count == n)
                    return values.last!
                }
                precondition(name == "\(Int(size.width))x\(Int(size.height))")
                controller.session.onResize(size)
                win.contentView!.layoutSubtreeIfNeeded()
                let actual = win.contentView!.bounds.size
                precondition(abs(actual.width - actual.height * size.width / size.height) < 2)
                if let original = saved[name] {
                    precondition(win.frame == original, "\(name) drifted from \(original) to \(win.frame)")
                } else {
                    let desktop = NSScreen.main!.visibleFrame
                    if name == "1856x2160" || name == "720x748" {
                        // Give each panel a user-chosen size as well as a position.
                        let width: CGFloat = name == "1856x2160" ? 514 : 430
                        win.setContentSize(CGSize(width: width, height: (width * size.height / size.width).rounded()))
                        controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
                    }
                    win.setFrameOrigin(CGPoint(x: desktop.minX + CGFloat(n * 4), y: max(win.frame.minY, desktop.minY)))
                    saved[name] = win.frame
                }
            }
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        }
        let size = CGSize(width: 968, height: 2376)
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let fitted = WindowPlacement(size: size, visible: bounds, chrome: 40, previous: .zero,
                                     saved: CGRect(x: -999, y: 2000, width: 500, height: 1320), longSide: 0)
        precondition(bounds.contains(fitted.frame) && fitted.minimum.height <= 680)
        let first = WindowPlacement.key(serial: "a", displayID: 0, size: size)
        precondition(first != WindowPlacement.key(serial: "a", displayID: 1, size: size))
        precondition(first != WindowPlacement.key(serial: "b", displayID: 0, size: size))
        print("Fold and Flip layouts, decoder changes, reopening and compact desktop passed")
    }

    private static func mirror(_ serial: String, defaults: UserDefaults) async throws {
        let controller = PhoneWindowController(device: Device(serial: serial, state: .ready, name: "Fold"),
                                               defaults: defaults) {}
        let session = controller.session
        let window = controller.window!
        let screen = window.contentView!.subviews.first as! ScreenView
        let context = CIContext()
        let counter = OSAllocatedUnfairLock(initialState: UInt8?.none)
        session.onFrame = { [render = session.onFrame] image in
            render(image)
            let value = marker(in: CIImage(cvPixelBuffer: image), context: context)
            counter.withLock { $0 = value }
        }
        let fit = session.onResize
        session.onResize = { [weak session] size in
            fit(size)
            print("Live display \(session?.displayID ?? -1), \(size)")
            fflush(nil)
        }
        func wait(_ message: String, seconds: Int = 10, for ready: () -> Bool) async throws {
            let until = ContinuousClock.now + .seconds(seconds)
            while !ready() {
                if case .failed(let reason) = session.state { throw AdbError(message: reason) }
                guard ContinuousClock.now < until else { throw AdbError(message: message) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        func mouse(_ type: NSEvent.EventType, pinch: Bool = false) -> NSEvent {
            let point = screen.convert(CGPoint(x: screen.bounds.width * 0.25, y: screen.bounds.height * 0.65), to: nil)
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: pinch ? .option : [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                      clickCount: 1, pressure: 1)!
        }
        func touch() async throws {
            window.contentView!.layoutSubtreeIfNeeded()
            guard let before = counter.withLock({ $0 }) else { throw AdbError(message: "Test marker lost") }
            screen.mouseDown(with: mouse(.leftMouseDown))
            screen.mouseUp(with: mouse(.leftMouseUp))
            try await wait("Touch did not reach the marker") { counter.withLock { $0 == before &+ 1 } }
        }
        defer { session.close() }
        session.connect()
        try await wait("Open the benchmark on the unfolded emulator", seconds: 20) {
            session.state == .live && counter.withLock { $0 != nil }
        }
        try await touch()
        let original = window.frame, openSize = session.videoSize
        let primary = session.displayID
        // The Pixel Fold reuses ID 0. Exercise a separate-ID switch too,
        // with a temporary virtual panel and explicit selection events.
        let other = try await Task.detached {
            try ServerLink.open(serial: serial, options: ["audio=false", "new_display=800x600/160"],
                                stream: .video, startup: AdbOperation(timeout: 12))
        }.value
        defer { other.close() }
        try await Task.sleep(for: .seconds(1))
        let displays = try await Task.detached {
            try Adb.shell(serial, "cmd display get-displays")
        }.value
        let ids = displays.split(separator: "\n").compactMap { line -> Int? in
            guard line.contains("type VIRTUAL"), line.contains("real 800 x 600"),
                  let match = line.firstMatch(of: /Display id (\d+):/) else { return nil }
            return Int(match.1)
        }
        guard ids.count == 1, let id = ids.first else { throw AdbError(message: "Test display missing") }
        precondition(session.displayID == primary && session.videoSize == openSize)
        session.followDisplay(id)
        try await wait("Separate display could not be decoded") {
            session.state == .live && session.displayID == id && session.videoSize == CGSize(width: 800, height: 600)
        }
        session.followDisplay(primary)
        try await wait("Primary display did not return") {
            session.state == .live && session.videoSize == openSize && counter.withLock { $0 != nil }
        }
        precondition(window.frame == original)
        try await touch()
        print("Ignored an unrelated virtual display. Explicit display switch \(primary) → \(id) → \(primary) passed")
        let actions = ["Fold closed", "Unfold", "Rotate the inner screen", "Fold closed",
                       "Unfold", "Restore the original orientation"]
        var frames = [NSStringFromSize(openSize): original]
        for (index, action) in actions.enumerated() {
            let previous = session.videoSize
            let pinch = index.isMultiple(of: 2)
            screen.mouseDown(with: mouse(.leftMouseDown, pinch: pinch))
            precondition(screen.activeTouchCount == (pinch ? 2 : 1))
            print(action + " now")
            fflush(nil)
            try await wait("No new display geometry", seconds: 120) {
                session.state == .live && session.videoSize != previous && counter.withLock { $0 != nil }
            }
            try await Task.sleep(for: .milliseconds(600))
            precondition(screen.activeTouchCount == 0, "A finger survived the screen transition")
            screen.mouseDragged(with: mouse(.leftMouseDragged))
            screen.mouseUp(with: mouse(.leftMouseUp))
            precondition(screen.activeTouchCount == 0)
            try await touch()
            let key = NSStringFromSize(session.videoSize)
            if let frame = frames[key] { precondition(window.frame == frame, "Window drifted on \(action)") }
            frames[key] = window.frame
        }
        precondition(session.videoSize == openSize && window.frame == original)
        print("Live fold, unfold, interrupted pinch and drag, fresh touches and frame restoration passed")
    }
}
