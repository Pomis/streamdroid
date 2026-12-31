import AppKit
import SwiftUI

/// Every open phone window, at most one per phone.
@MainActor
final class PhoneWindows {
    static let shared = PhoneWindows()
    private var controllers: [String: PhoneWindowController] = [:]

    var active: PhoneSession? { activeController?.session }
    var activeController: PhoneWindowController? {
        let controller = NSApp.keyWindow?.windowController
        return controller as? PhoneWindowController
            ?? (controller as? FilesWindowController).flatMap { controllers[$0.session.device.serial] }
    }

    /// `quietly` shows the window without taking the keyboard from another app.
    func open(_ device: Device, quietly: Bool = false) {
        let controller = controllers[device.serial] ?? {
            let controller = PhoneWindowController(device: device) { [weak self] in
                self?.controllers[device.serial] = nil
            }
            controllers[device.serial] = controller
            controller.session.connect()
            return controller
        }()
        if quietly {
            controller.window?.orderFrontRegardless()
        } else {
            NSApp.activate()
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    func devicesChanged(_ devices: [Device]) {
        for (serial, controller) in controllers {
            controller.session.deviceChanged(devices.first { $0.serial == serial })
        }
    }

    func closeAll() { controllers.values.forEach { $0.session.close() } }
}

final class PhoneWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    let session: PhoneSession
    private let screen: ScreenView
    private let onClose: () -> Void
    private var status: NSView!
    private weak var preview: ScreenshotPreview?
    /// Takes a screenshot, or stops the recording while there is one.
    private let capture = NSToolbarItem(itemIdentifier: .init("capture"))
    private(set) var files: FilesWindowController?
    private var frameKey: String?
    private let defaults: UserDefaults
    private var sizeKey: String { "longSide.\(session.device.serial)" }

    init(device: Device, defaults: UserDefaults = .standard, onClose: @escaping () -> Void) {
        self.defaults = defaults
        session = PhoneSession(device: device)
        screen = ScreenView(session: session)
        self.onClose = onClose
        let window = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)

        window.title = device.name
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenNone)
        window.toolbarStyle = .unifiedCompact
        let toolbar = NSToolbar(identifier: "phone")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        let content = NSView()
        status = NSHostingView(rootView: StatusView(session: session))
        let notice = NSHostingView(rootView: NoticeView(session: session))
        for view in [screen, status!, notice] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        (status as? NSHostingView<StatusView>)?.sizingOptions = []
        for view in [screen, status!] {
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: content.topAnchor),
                view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            ])
        }
        // Let fallback and error messages clear the screenshot thumbnail.
        let noticeBottom = notice.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        noticeBottom.priority = .defaultLow
        NSLayoutConstraint.activate([
            notice.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            noticeBottom,
            notice.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -24),
        ])
        window.contentView = content
        window.initialFirstResponder = screen

        session.onShutter = { [weak screen] in screen?.flash() }
        session.onScreenshot = { [weak self, weak notice] image, png, file in
            guard let self, let content = self.window?.contentView, let notice else { return }
            self.preview?.removeFromSuperview()
            let preview = ScreenshotPreview(thumbnail: image, png: png, file: file)
            self.preview = preview
            preview.show(in: content, below: notice)
        }
        session.onChange = { [weak self] in self?.refresh() }
        session.onResize = { [weak self] in self?.fit($0) }
        session.acceptsClipboard = { [weak self] in self?.window?.isKeyWindow ?? false }
        fit(CGSize(width: 1080, height: 2340), placeholder: true)
        // Import a pre-foldable window position only as the initial anchor.
        window.setFrameUsingName("phone.\(device.serial)")
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Size

    private func fit(_ size: CGSize, placeholder: Bool = false) {
        guard let window, size.width > 0, size.height > 0 else { return }
        let key = WindowPlacement.key(serial: session.device.serial, displayID: session.displayID, size: size)
        guard key != frameKey else { return }
        rememberFrame()
        frameKey = nil // Ignore delegate callbacks while applying the next shape.
        let saved = placeholder ? nil : defaults.string(forKey: key).map(NSRectFromString).flatMap {
            $0.isEmpty || !$0.midX.isFinite || !$0.midY.isFinite ? nil : $0
        }
        let display = saved.flatMap { frame in NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) } }
        let visible = (display ?? window.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let placement = WindowPlacement(size: size, visible: visible, chrome: window.frame.height - window.contentLayoutRect.height,
                                        previous: window.frame, saved: saved, longSide: defaults.double(forKey: sizeKey))
        window.contentAspectRatio = size
        window.contentMinSize = placement.minimum
        window.setFrame(placement.frame, display: true)
        window.titleVisibility = window.frame.width < 400 ? .hidden : .visible
        if !placeholder { frameKey = key }
    }

    private func rememberFrame() {
        guard let window, let frameKey else { return }
        defaults.set(NSStringFromRect(window.frame), forKey: frameKey)
    }

    func windowDidMove(_ notification: Notification) { rememberFrame() }

    /// A phone-shaped window has room for the buttons or the name, not both.
    /// Without this the buttons would fold into an overflow menu.
    func windowDidResize(_ notification: Notification) {
        window?.titleVisibility = (window?.frame.width ?? 0) < 400 ? .hidden : .visible
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        rememberFrame()
        defaults.set(Double(max(screen.bounds.width, screen.bounds.height)), forKey: sizeKey)
    }

    func windowDidResignKey(_ notification: Notification) { screen.liftFingers() }

    func windowWillClose(_ notification: Notification) {
        rememberFrame()
        session.onScreenshot = nil
        preview?.removeFromSuperview()
        files?.close()
        session.close()
        onClose()
    }

    private func refresh() {
        window?.title = session.device.name
        status.isHidden = session.state == .live
        let recording = session.isRecording
        capture.image = NSImage(
            systemSymbolName: recording ? "stop.circle.fill" : "camera", accessibilityDescription: capture.label)?
            .withSymbolConfiguration(recording ? .init(paletteColors: [.white, .systemRed]) : .init())
        capture.label = recording ? "Stop Recording" : "Screenshot"
        let sound = session.recordsSound ? "with sound" : "without sound"
        capture.toolTip = recording ? "Stop and save recording (\(sound))" : "Copy and save a screenshot"
        window?.toolbar?.validateVisibleItems()
    }

    @objc func showFiles() {
        guard let window else { return }
        let files = files ?? FilesWindowController(session: session, beside: window)
        self.files = files
        files.window?.level = window.level
        files.showWindow(nil)
    }

    var isOnTop: Bool { window?.level == .floating }
    func toggleOnTop() {
        window?.level = isOnTop ? .normal : .floating
        files?.window?.level = window?.level ?? .normal
    }

    // MARK: Toolbar

    private static let phoneKeys = NSToolbarItem.Identifier("keys")
    private static let browse = NSToolbarItem.Identifier("files")
    private static let more = NSToolbarItem.Identifier("more")

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.phoneKeys, capture.itemIdentifier, Self.browse, Self.more]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        func symbol(_ name: String, _ label: String) -> NSImage {
            NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
        }
        switch id {
        case Self.phoneKeys:
            // The shapes Android itself uses.
            let labels = ["Back", "Home", "Recent Apps"]
            let group = NSToolbarItemGroup(
                itemIdentifier: id,
                images: [symbol("arrowtriangle.backward", labels[0]), symbol("circle", labels[1]),
                         symbol("square", labels[2])],
                selectionMode: .momentary, labels: labels, target: self, action: #selector(pressKey))
            zip(group.subitems, ["Back (right-click)", "Home (middle-click)", "Recent apps"])
                .forEach { $0.toolTip = $1 }
            group.label = "Phone Keys"
            return group
        case capture.itemIdentifier:
            capture.isBordered = true
            capture.target = self
            capture.action = #selector(captureScreen)
            return capture
        case Self.browse:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = symbol("folder", "Files")
            item.label = "Files"
            item.toolTip = "Photos and downloads, to drag to the Mac"
            item.isBordered = true
            item.target = self
            item.action = #selector(showFiles)
            return item
        case Self.more:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.image = symbol("ellipsis", "More")
            item.label = "More"
            item.showsIndicator = false
            item.menu = NSMenu()
            item.menu.delegate = self
            return item
        default: return nil
        }
    }

    @objc private func pressKey(_ group: NSToolbarItemGroup) {
        switch group.selectedIndex {
        case 0: session.back()
        case 1: session.home()
        default: session.recents()
        }
        window?.makeFirstResponder(screen)
    }

    @objc private func captureScreen() {
        if session.isRecording { session.toggleRecording() } else { session.takeScreenshot() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String, on: Bool = false, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, run: action)
            item.isEnabled = enabled
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        let session = session, serial = session.device.serial
        add(session.isRecording ? "Stop Recording" : "Record Screen", "record.circle") { session.toggleRecording() }
        if session.device.sharesSound {
            add("Record Sound Too", "waveform", on: session.recordsSound, enabled: !session.isRecording) {
                session.toggleRecordedSound()
            }
        }
        menu.addItem(.separator())
        add("Play Sound on This Mac", "speaker.wave.2", on: session.hasSound,
            enabled: session.device.sharesSound && session.state == .live) { session.toggleSound() }
        add("Turn Off Phone's Display", "moon", on: session.isDisplayOff) { session.toggleDisplay() }
        menu.addItem(.separator())
        add("Rotate", "rotate.right") { session.send(.rotate) }
        add("Notifications", "bell") { session.send(.notifications) }
        add("Lock or Wake", "lock") { session.power() }
        menu.addItem(.separator())
        add("Keep on Top", "pin", on: isOnTop) { [weak self] in self?.toggleOnTop() }
        add("Open When Connected", "cable.connector", on: AutoOpen.contains(serial)) { AutoOpen.toggle(serial) }
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// Covers the screen while there is no picture.
struct StatusView: View {
    let session: PhoneSession

    var body: some View {
        VStack(spacing: 14) {
            switch session.state {
            case .connecting:
                ProgressView()
                Text("Connecting").foregroundStyle(.secondary)
            case .unplugged:
                Image(systemName: "cable.connector.slash").font(.largeTitle).foregroundStyle(.secondary)
                Text(session.device.state == .unauthorized
                    ? "Allow USB debugging on the phone" : "\(session.device.name) is not connected")
                Text("It will continue here when it is back.").font(.callout).foregroundStyle(.secondary)
            case let .failed(reason):
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.secondary)
                Text(reason).textSelection(.enabled)
                Button("Try Again") { session.connect() }
            case .live:
                EmptyView()
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

/// A short message at the bottom. Click it to find the file.
struct NoticeView: View {
    let session: PhoneSession

    var body: some View {
        if let notice = session.notice {
            Button {
                if let file = notice.file { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            } label: {
                HStack(spacing: 8) {
                    if notice.isBusy { ProgressView().controlSize(.small) }
                    Text(notice.text).lineLimit(2)
                    if notice.file != nil { Text("Show").foregroundStyle(.secondary) }
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}
