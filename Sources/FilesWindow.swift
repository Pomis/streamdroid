import AppKit
import UniformTypeIdentifiers

/// The phone's photos and downloads, to drag to the Mac.
final class FilesWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout, NSFilePromiseProviderDelegate {
    let session: PhoneSession
    let grid = FilesView()
    private(set) var files: [PhoneFile] = []
    private(set) var place = PhoneFiles.Place.photos
    private let layout = NSCollectionViewFlowLayout()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let switcher = NSSegmentedControl(
        labels: ["Photos", "Downloads"], trackingMode: .selectOne, target: nil, action: nil)
    private var loading = 0
    private var isLoading = false
    private var serial: String { session.device.serial }

    private(set) lazy var previews = FilePreviews(serial: serial)

    func windowWillClose(_ notification: Notification) {
        previews = FilePreviews(serial: serial)
    }

    private let copies: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(session: PhoneSession, beside phone: NSWindow) {
        self.session = session
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 372, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = "Files on \(session.device.name)"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        window.contentMinSize = CGSize(width: 260, height: 240)
        let toolbar = NSToolbar(identifier: "files")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Self.places]
        window.toolbar = toolbar

        switcher.target = self
        switcher.action = #selector(switchPlace)
        switcher.selectedSegment = 0

        layout.minimumInteritemSpacing = 4
        layout.minimumLineSpacing = 4
        layout.sectionInset = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        grid.collectionViewLayout = layout
        grid.dataSource = self
        grid.delegate = self
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.backgroundColors = [.clear]
        grid.register(FileCell.self, forItemWithIdentifier: FileCell.id)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.setDraggingSourceOperationMask([], forLocal: true)
        grid.open = { [weak self] in self?.openSelected() }
        let menu = NSMenu()
        for (title, action) in [
            ("Open", #selector(openSelected)), ("Copy", #selector(FilesView.copy(_:))),
            ("Save to Downloads", #selector(saveSelected)),
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                .target = action == #selector(FilesView.copy(_:)) ? grid : self
        }
        grid.menu = menu
        grid.copySelected = { [weak self] in self?.copySelected() }

        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let content = NSView()
        for view in [scroll, message, spinner] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            message.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -40),
            spinner.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        window.contentView = content
        window.initialFirstResponder = grid
        place(window, beside: phone)
        load()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// To the right of the phone, or to the left when there is no room.
    private func place(_ window: NSWindow, beside phone: NSWindow) {
        guard let visible = (phone.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        frame.origin.x = phone.frame.maxX + 12
        if frame.maxX > visible.maxX { frame.origin.x = phone.frame.minX - 12 - frame.width }
        frame.origin.x = max(visible.minX, min(visible.maxX - frame.width, frame.origin.x))
        frame.origin.y = max(visible.minY, phone.frame.maxY - frame.height)
        window.setFrame(frame, display: false)
    }

    // MARK: Loading

    @objc private func switchPlace() { show(PhoneFiles.Place(rawValue: switcher.selectedSegment) ?? .photos) }

    func show(_ place: PhoneFiles.Place) {
        switcher.selectedSegment = place.rawValue
        guard place != self.place else { return }
        self.place = place
        files = []
        grid.reloadData()
        load()
    }

    func load() {
        isLoading = true
        loading += 1
        let id = loading, place = place, serial = serial
        message.stringValue = ""
        if files.isEmpty { spinner.startAnimation(nil) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try PhoneFiles.list(place, on: serial) }
            DispatchQueue.main.async {
                guard let self, self.loading == id else { return }
                self.isLoading = false
                self.spinner.stopAnimation(nil)
                switch result {
                case let .success(files):
                    self.message.stringValue = files.isEmpty
                        ? place == .photos ? "No photos on this phone" : "Nothing in Downloads" : ""
                    guard files != self.files else { return }
                    let selected = Set(self.selected)
                    self.files = files
                    self.grid.reloadData()
                    self.grid.selectionIndexPaths = Set(files.indices.filter { selected.contains(files[$0]) }
                        .map { IndexPath(item: $0, section: 0) })
                case let .failure(error):
                    if self.files.isEmpty { self.message.stringValue = error.localizedDescription }
                }
            }
        }
    }

    /// New photos and downloads show up when the user comes back.
    func windowDidBecomeKey(_ notification: Notification) { if !isLoading { load() } }

    // MARK: Grid

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { files.count }

    func collectionView(
        _ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath
    ) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: FileCell.id, for: path) as! FileCell
        cell.show(files[path.item], named: place == .downloads, previews: previews)
        return cell
    }

    func collectionView(
        _ collectionView: NSCollectionView, layout: NSCollectionViewLayout, sizeForItemAt path: IndexPath
    ) -> NSSize {
        let width = collectionView.bounds.width - 16
        let columns = max(2, ((width + 4) / 104).rounded(.down))
        let side = ((width - (columns - 1) * 4) / columns).rounded(.down)
        return NSSize(width: side, height: place == .downloads ? side + 14 : side)
    }

    func windowDidResize(_ notification: Notification) { layout.invalidateLayout() }

    // MARK: Dragging out

    func collectionView(
        _ collectionView: NSCollectionView, pasteboardWriterForItemAt path: IndexPath
    ) -> NSPasteboardWriting? { promise(files[path.item]) }

    func promise(_ file: PhoneFile) -> NSFilePromiseProvider {
        let promise = NSFilePromiseProvider(fileType: file.type.identifier, delegate: self)
        promise.userInfo = file
        return promise
    }

    func filePromiseProvider(_ promise: NSFilePromiseProvider, fileNameForType type: String) -> String {
        (promise.userInfo as? PhoneFile)?.name ?? "File"
    }

    func operationQueue(for promise: NSFilePromiseProvider) -> OperationQueue { copies }

    nonisolated func filePromiseProvider(
        _ promise: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        guard let file = promise.userInfo as? PhoneFile else { return completionHandler(CocoaError(.fileNoSuchFile)) }
        let serial = DispatchQueue.main.sync { () -> String in
            self.session.show(.init(text: "Copying \(file.name) to the Mac", isBusy: true))
            return self.serial
        }
        let result = Result { try PhoneFiles.copy(file, from: serial, to: url) }
        DispatchQueue.main.async {
            switch result {
            case .success: self.session.show(.init(text: "\(file.name) copied", file: url))
            case let .failure(error): self.session.show(.init(text: error.localizedDescription))
            }
        }
        switch result {
        case .success: completionHandler(nil)
        case let .failure(error): completionHandler(error)
        }
    }

    // MARK: Without dragging

    private var selected: [PhoneFile] {
        grid.selectionIndexPaths.map(\.item).sorted().filter(files.indices.contains).map { files[$0] }
    }

    @objc func openSelected() {
        copy(selected, to: temporaryFolder()) { $0.forEach { NSWorkspace.shared.open($0) } }
    }

    @objc func saveSelected() {
        guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        copy(selected, to: folder) { [session] in
            session.show(.init(text: $0.count == 1 ? "\($0[0].lastPathComponent) is in Downloads"
                : "\($0.count) files are in Downloads", file: $0[0]))
        }
    }

    func copySelected() {
        copy(selected, to: temporaryFolder()) { [session] in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects($0 as [NSURL])
            session.show(.init(text: $0.count == 1 ? "\($0[0].lastPathComponent) copied" : "\($0.count) files copied"))
        }
    }

    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("streamdroid-\(UUID().uuidString)", isDirectory: true)
    }

    private func copy(_ files: [PhoneFile], to folder: URL, then done: @escaping @MainActor ([URL]) -> Void) {
        guard !files.isEmpty else { return }
        session.show(.init(
            text: files.count == 1 ? "Copying \(files[0].name)" : "Copying \(files.count) files", isBusy: true))
        let serial = serial, session = session
        copies.addOperation {
            let result = Result { () -> [URL] in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                return try files.map { file in
                    let url = Self.free(folder.appendingPathComponent(file.name))
                    try PhoneFiles.copy(file, from: serial, to: url)
                    return url
                }
            }
            DispatchQueue.main.async {
                switch result {
                case let .success(urls): done(urls)
                case let .failure(error): session.show(.init(text: error.localizedDescription))
                }
            }
        }
    }

    /// Never writes over a file that is already there.
    private nonisolated static func free(_ url: URL) -> URL {
        var result = url, number = 2
        let name = url.deletingPathExtension().lastPathComponent, type = url.pathExtension
        while FileManager.default.fileExists(atPath: result.path) {
            result = url.deletingLastPathComponent()
                .appendingPathComponent("\(name) \(number)" + (type.isEmpty ? "" : ".\(type)"))
            number += 1
        }
        return result
    }

    // MARK: Toolbar

    private static let places = NSToolbarItem.Identifier("places")

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.places] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.places] }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = switcher
        return item
    }
}

/// Adds double-click, ⌘C, and a right-click that selects what it is on.
final class FilesView: NSCollectionView {
    var open: () -> Void = {}
    var copySelected: () -> Void = {}

    @objc func copy(_ sender: Any?) { copySelected() }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2, indexPathForItem(at: convert(event.locationInWindow, from: nil)) != nil { open() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        if !selectionIndexPaths.contains(path) { selectionIndexPaths = [path] }
        return super.menu(for: event)
    }
}

private final class FileCell: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("file")
    private static let pictures: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private let picture = CALayer()
    private let label = NSTextField(labelWithString: "")
    private let play = NSImageView()
    private var file: PhoneFile?
    private var work: Operation?
    private var isPhoto = false

    override func loadView() {
        view = FileCellView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 6
        picture.cornerRadius = 4
        picture.masksToBounds = true
        view.layer?.addSublayer(picture)
        label.font = .systemFont(ofSize: 11)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        play.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: "Video")?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular)
                .applying(.init(paletteColors: [.white, .black.withAlphaComponent(0.5)])))
        view.addSubview(label)
        view.addSubview(play)
        (view as? FileCellView)?.onLayout = { [weak self] in self?.arrange() }
    }

    private func arrange() {
        let bounds = view.bounds.insetBy(dx: 3, dy: 3), text: CGFloat = label.isHidden ? 0 : 17
        var area = CGRect(x: bounds.minX, y: bounds.minY + text, width: bounds.width, height: bounds.height - text)
        play.frame = CGRect(x: area.midX - 15, y: area.midY - 15, width: 30, height: 30)
        if !isPhoto { area = area.insetBy(dx: area.width * 0.18, dy: area.height * 0.18) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = area
        picture.contentsScale = view.window?.backingScaleFactor ?? 2
        CATransaction.commit()
        label.frame = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 15)
    }

    func show(_ file: PhoneFile, named: Bool, previews: FilePreviews) {
        work?.cancel()
        self.file = file
        label.stringValue = file.name
        label.isHidden = !named
        view.toolTip = file.detail
        view.setAccessibilityLabel(file.name)
        set(previews.cachedPicture(of: file))
        guard !isPhoto, file.galleryID != nil || file.type.conforms(to: .image) else { return }
        let work = BlockOperation()
        work.addExecutionBlock { [weak self, weak work] in
            guard work?.isCancelled == false,
                  let picture = previews.picture(of: file) else { return }
            DispatchQueue.main.async { if self?.file == file { self?.set(picture) } }
        }
        self.work = work
        Self.pictures.addOperation(work)
    }

    private func set(_ image: NSImage?) {
        isPhoto = image != nil
        play.isHidden = !isPhoto || file?.isVideo != true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image ?? icon()
        picture.contentsGravity = isPhoto ? .resizeAspectFill : .resizeAspect
        CATransaction.commit()
        arrange()
    }

    private func icon() -> NSImage {
        let icon = NSWorkspace.shared.icon(for: file?.type ?? .data).copy() as! NSImage
        icon.size = NSSize(width: 128, height: 128) // or the smallest version is stretched
        return icon
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        work?.cancel()
        file = nil
    }

    override var isSelected: Bool { didSet { tint() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { tint() } }
    private func tint() {
        let on = isSelected || highlightState == .forSelection
        view.layer?.backgroundColor = on ? NSColor.controlAccentColor.cgColor : nil
        label.textColor = on ? .alternateSelectedControlTextColor : .labelColor
    }

    /// What follows the pointer in a drag.
    override var draggingImageComponents: [NSDraggingImageComponent] {
        guard let image = picture.contents as? NSImage else { return super.draggingImageComponents }
        let part = NSDraggingImageComponent(key: .icon)
        let area = picture.frame
        part.contents = NSImage(size: area.size, flipped: false) { rect in
            let scale = self.isPhoto
                ? max(rect.width / image.size.width, rect.height / image.size.height)
                : min(rect.width / image.size.width, rect.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
            image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                  width: size.width, height: size.height))
            return true
        }
        part.frame = area
        return [part]
    }
}

private final class FileCellView: NSView {
    var onLayout: () -> Void = {}
    override func layout() { super.layout(); onLayout() }
}
