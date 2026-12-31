import AppKit
import CoreImage
import MediaAccessibility

@main @MainActor
struct ScreenshotInteractions {
    static func main() async throws {
        _ = NSApplication.shared
        let serial = CommandLine.arguments.dropFirst().first
        if let serial { precondition(serial.wholeMatch(of: /emulator-[0-9]+/) != nil) }
        let device = Device(serial: serial ?? "preview-test", state: .ready, name: "Phone")
        let suite = "dev.pomisoft.preview-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PhoneWindowController(device: device, defaults: defaults) {}
        let window = controller.window!, content = window.contentView!, session = controller.session
        let screen = content.subviews.first as! ScreenView
        let clipboard = NSPasteboard.withUniqueName()
        let drag = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally(); drag.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Phone #1 screenshot.png")

        func preview() -> ScreenshotPreview? {
            content.layoutSubtreeIfNeeded()
            let views = content.subviews.compactMap { $0 as? ScreenshotPreview }
            precondition(views.count <= 1)
            return views.first
        }

        func capture(width: Int, height: Int, mirror: Bool) throws -> Screenshot.Picture {
            let frame = CIImage(color: CIColor(red: 0.1, green: 0.5, blue: 1))
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            let shot = Screenshot(fallback: frame)
            let fallback = try shot.capture(serial: "test", useDefaultDisplay: false)
            return try mirror ? fallback : shot.capture(serial: "test") { _ in fallback.png }
        }

        if serial != nil {
            session.connect()
            defer { session.close() }
            let deadline = ContinuousClock.now + .seconds(30)
            while session.state == .connecting, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            precondition(session.state == .live, "Could not connect to emulator")
            session.takeScreenshot(to: file, clipboard: clipboard)
            while preview() == nil && session.notice == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let shot = preview() else { fatalError("Missing live screenshot") }
            let data = try Data(contentsOf: file)
            precondition(session.notice == nil && clipboard.data(forType: .png) == data)
            precondition(shot.dragItem().data(forType: .png) == data)
            precondition(shot.dragItem().string(forType: .fileURL) == file.absoluteString)
            print("Live phone capture, clipboard and drag match the saved PNG (\(data.count) bytes)")
            return
        }

        let original = try capture(width: 1080, height: 2400, mirror: false)
        let landscape = try capture(width: 2400, height: 1080, mirror: true)
        let saved = try StagedFile.save(original.png, to: file)
        let numbered = try StagedFile.save(landscape.png, to: file)
        precondition(saved != numbered)
        session.onResize(CGSize(width: 1080, height: 2400))
        session.onShutter()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !MADimFlashingLightsEnabled() {
            precondition(screen.layer?.sublayers?.last?.animation(forKey: "flash") != nil)
        }
        session.finishScreenshot(original, saved: saved, clipboard: clipboard)
        guard let first = preview() else { fatalError("Missing thumbnail") }
        precondition(clipboard.data(forType: .png) == original.png && session.notice == nil)
        precondition(first.frame.height > 100 && first.frame.height <= 150)
        precondition(first.frame.width < first.frame.height && content.bounds.contains(first.frame))
        precondition(content.hitTest(CGPoint(x: first.frame.midX, y: first.frame.midY)) === first)
        precondition(content.hitTest(CGPoint(x: content.bounds.midX, y: content.bounds.midY)) !== first)
        precondition(original.thumbnail?.height == 288)
        precondition(drag.writeObjects([first.dragItem()]))
        let reader = drag.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        precondition(reader == [saved] && drag.data(forType: .png) == original.png)

        session.onResize(CGSize(width: 2400, height: 1080))
        precondition(preview() === first && content.bounds.contains(first.frame))
        session.finishScreenshot(landscape, saved: numbered, clipboard: clipboard)
        guard let second = preview() else { fatalError("Missing fallback thumbnail") }
        precondition(first.superview == nil && second.frame.width > second.frame.height)
        precondition(session.notice?.file == numbered && session.notice?.text.contains("Mirrored frame") == true)
        precondition(clipboard.data(forType: .png) == landscape.png)
        precondition(drag.data(forType: .png) == original.png, "A new shot overwrote the drag")
        let item = second.dragItem()
        precondition(item.string(forType: .fileURL) == numbered.absoluteString && item.data(forType: .png) == landscape.png)
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 1, pressure: 1)!
        second.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(5300))
        precondition(preview() === second)
        second.mouseExited(with: event)
        let deadline = ContinuousClock.now + .seconds(8)
        while preview() != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(preview() == nil && FileManager.default.fileExists(atPath: numbered.path))
        session.finishScreenshot(original, saved: saved, clipboard: clipboard)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        precondition(preview() == nil)
        print("Shutter, thumbnail placement, clipboard, file and PNG drag, replacement, hover and dismissal passed")
    }
}
