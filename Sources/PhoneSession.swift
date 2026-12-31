import AppKit
import AVFoundation
import Observation
import os

/// One mirrored phone: the live link and everything the window can ask of it.
@MainActor @Observable
final class PhoneSession {
    enum State: Equatable { case connecting, live, unplugged, failed(String) }
    struct Notice: Equatable {
        var text: String
        var isBusy = false
        var file: URL?
    }

    private(set) var device: Device
    private(set) var state: State = .connecting
    private(set) var displayID = 0
    private(set) var videoSize = CGSize.zero
    private(set) var notice: Notice?
    private var recording: Recorder? {
        didSet { connection?.tap.recorder = recording }
    }
    var isRecording: Bool { recording != nil }
    var recordsSound: Bool { recording?.hasSound ?? (RecordedSound.isOn && device.sharesSound) }
    private(set) var hasSound = false
    private(set) var isDisplayOff = false

    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var onShutter: () -> Void = {}
    @ObservationIgnored var onScreenshot: ((CGImage, Data, URL) -> Void)?
    @ObservationIgnored var onInputReset: () -> Void = {}
    @ObservationIgnored var onResize: (CGSize) -> Void = { _ in }
    /// Takes clipboard text from the phone only while its window is in use.
    @ObservationIgnored var acceptsClipboard: () -> Bool = { false }
    /// Called on the reader thread.
    @ObservationIgnored var onFrame: @Sendable (CVPixelBuffer) -> Void = { _ in }

    #if DEBUG
    /// Tells the test driver that a decoded frame arrived.
    private nonisolated let probe = OSAllocatedUnfairLock(initialState: (@Sendable () -> Void)?.none)
    nonisolated var onFrameProbe: (@Sendable () -> Void)? {
        get { probe.withLock { $0 } }
        set { probe.withLock { $0 = newValue } }
    }
    #endif

    @ObservationIgnored private var displays: DisplayObserver?
    @ObservationIgnored private var connection: MirrorConnection?
    @ObservationIgnored private let macSound = SoundSource()
    @ObservationIgnored private let recordedSound = SoundSource()
    @ObservationIgnored private let captureQueue = DispatchQueue(label: "streamdroid.screenshots", qos: .userInitiated)
    @ObservationIgnored private var reconnect: Task<Void, Never>?
    @ObservationIgnored private var liveSince: ContinuousClock.Instant?
    @ObservationIgnored private var noticeID = 0
    @ObservationIgnored private var copyRequested: Date?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var pendingDrops: [(file: URL, folder: String, cleanup: URL?)] = []
    @ObservationIgnored private var transferTask: Task<Void, Never>?

    /// Everything that comes from the Mac's keyboard goes through here.
    @ObservationIgnored private(set) lazy var typing = TypingQueue { [weak self] in self?.send($0) }

    init(device: Device) { self.device = device }

    // MARK: Connection

    func connect() {
        guard displays == nil else { return }
        reconnect?.cancel()
        reconnect = nil
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(.resetVideo) }
            }
        }
        set(.connecting)
        displays = DisplayObserver(serial: device.serial) { [weak self] id in
            self?.followDisplay(id)
        }
    }

    func followDisplay(_ id: Int) {
        guard displays != nil, connection == nil || displayID != id else { return }
        if connection != nil {
            onInputReset()
            typing.clear()
            copyRequested = nil
            connection?.close()
            recording?.split()
            videoSize = .zero
            isDisplayOff = false
        }
        reconnect?.cancel()
        reconnect = nil
        displayID = id
        set(.connecting)
        connection = MirrorConnection(serial: device.serial, displayID: id, recorder: recording, onFrame: {
            [weak self, onFrame] image in
            onFrame(image)
            #if DEBUG
            self?.onFrameProbe?()
            #endif
        }, onSize: { [weak self] size in
            guard let self else { return }
            let changed = self.videoSize != size
            self.videoSize = size
            // scrcpy rejects touches tagged with the old video dimensions.
            if changed { self.onInputReset() }
            self.liveSince = self.liveSince ?? .now
            self.onResize(size)
            self.set(.live)
        }, onClipboard: { [weak self] in self?.receive($0) },
           onEnd: { [weak self] in self?.ended($0) })
    }

    func close() {
        displays?.close()
        displays = nil
        onInputReset()
        videoSize = .zero
        reconnect?.cancel()
        reconnect = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        copyRequested = nil
        typing.clear()
        hasSound = false
        stopRecording()
        macSound.stop()
        recordedSound.stop()
        connection?.close()
        connection = nil
        liveSince = nil
        isDisplayOff = false
    }

    func deviceChanged(_ device: Device?) {
        guard let device else {
            if state != .unplugged { drop(to: .unplugged) }
            return
        }
        let wasReady = self.device.state == .ready
        self.device = device
        onChange()
        if device.state != .ready {
            drop(to: .unplugged)
        } else if state == .unplugged || !wasReady {
            connect()
        }
    }

    private func drop(to state: State) {
        close()
        set(state)
    }

    private func ended(_ error: Error) {
        // A link that worked for a while is worth another try. One that never
        // worked would only fail again.
        let retry = liveSince.map { $0.duration(to: .now) > .seconds(5) } ?? false
        // A disappearing panel may end the stream before the display
        // notification arrives. Give the observer time to hand it over.
        guard reconnect == nil else { return }
        set(.connecting)
        reconnect = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard let self else { return }
            self.reconnect = nil
            self.drop(to: retry ? .connecting : .failed(error.localizedDescription))
            if retry { self.connect() }
        }
    }

    private func set(_ state: State) {
        self.state = state
        onChange()
    }

    // MARK: Control

    func send(_ message: ControlMessage) {
        guard state == .live else { return }
        do { try connection?.send(message) }
        catch { show(Notice(text: error.localizedDescription)) }
    }

    func press(_ code: Int32, meta: Int32 = 0) {
        send(.key(.down, code: code, meta: meta))
        send(.key(.up, code: code, meta: meta))
    }

    func back() { send(.backOrWake(.down)); send(.backOrWake(.up)) }
    func home() { press(3) }
    func recents() { press(187) }
    func power() { press(26) }
    func volume(up: Bool) { press(up ? 24 : 25) }

    func toggleDisplay() {
        isDisplayOff.toggle()
        send(.displayPower(!isDisplayOff))
        onChange()
    }

    /// Copy or cut on the phone. The text comes back a moment later, and by
    /// then the user may already be in another app, ready to paste.
    func copy(cut: Bool) {
        copyRequested = Date()
        send(.copy(cut: cut))
    }

    private func receive(_ clipboard: String) {
        let isAnswer = copyRequested.map { Date().timeIntervalSince($0) < 3 } ?? false
        copyRequested = nil
        guard isAnswer || acceptsClipboard() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clipboard, forType: .string)
    }

    // MARK: Sound

    func toggleSound() {
        guard state == .live, device.sharesSound else { return }
        hasSound.toggle()
        updateSound()
        onChange()
    }

    func toggleRecordedSound() {
        guard !isRecording, device.sharesSound else { return }
        RecordedSound.toggle()
    }

    /// Starts and stops the sound to match what is wanted now. The Mac plays
    /// what the phone would play, at the phone's volume. A recording gets its
    /// own copy at full volume, or shares the Mac's before Android 13.
    private func updateSound() {
        let serial = device.serial, both = device.playsWhileSharing
        let recorder = recordsSound ? recording : nil
        let shared = hasSound && !both
        if shared || recorder == nil { recordedSound.stop() }
        if hasSound {
            macSound.start(serial: serial, plays: true, phoneKeepsPlaying: false,
                           recorder: shared ? recorder : nil) { [weak self] error in
                guard let self else { return }
                self.hasSound = false
                if let error { self.show(Notice(text: error.localizedDescription)) }
                self.updateSound()
                self.onChange()
            }
        } else {
            macSound.stop()
        }
        if let recorder, !shared {
            recordedSound.start(serial: serial, plays: false, phoneKeepsPlaying: both, recorder: recorder) {
                [weak self] _ in
                self?.show(Notice(text: "The phone stopped sharing its sound. The recording goes on without it."))
            }
        }
    }

    // MARK: Captures

    private static func timestamp() -> String {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return date.string(from: Date())
    }

    private func captureURL(_ type: String) -> URL {
        let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StreamDroid", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = device.name.replacingOccurrences(of: "/", with: "-")
        return folder.appendingPathComponent("\(name) \(Self.timestamp()).\(type)")
    }

    func takeScreenshot(to destination: URL? = nil, clipboard: NSPasteboard = .general) {
        guard state == .live, let screenshots = connection?.screenshots else {
            return show(Notice(text: "Wait for the phone to connect."))
        }
        onShutter()
        // Android screencap defaults to the main panel and uses physical
        // IDs, unlike the logical IDs used by scrcpy.
        let serial = device.serial, url = destination ?? captureURL("png"), shot = screenshots.snapshot()
        let useDefaultDisplay = displayID == 0
        // Complete the requested save and copy even if the window closes.
        let finish: @MainActor @Sendable (Result<(Screenshot.Picture, URL), Error>) -> Void = { [self] result in
            switch result {
            case let .success((picture, saved)):
                finishScreenshot(picture, saved: saved, clipboard: clipboard)
            case let .failure(error): show(Notice(text: error.localizedDescription))
            }
        }
        captureQueue.async {
            let result = Result {
                let picture = try shot.capture(serial: serial, useDefaultDisplay: useDefaultDisplay)
                let saved = try StagedFile.save(picture.png, to: url)
                return (picture, saved)
            }
            DispatchQueue.main.async { finish(result) }
        }
    }

    func finishScreenshot(_ picture: Screenshot.Picture, saved: URL, clipboard: NSPasteboard) {
        clipboard.clearContents()
        let copied = clipboard.setData(picture.png, forType: .png)
        if let thumbnail = picture.thumbnail, let onScreenshot {
            onScreenshot(thumbnail, picture.png, saved)
            if copied && !picture.fromMirror { return }
        }
        let source = picture.fromMirror ? "Mirrored frame" : "Screenshot"
        show(Notice(text: source + (copied ? " copied and saved" : " saved"), file: saved))
    }

    func toggleRecording() {
        if isRecording { return stopRecording() }
        guard state == .live else { return }
        recording = Recorder(base: captureURL("mp4"), hasSound: recordsSound, onFailure: { [weak self] recorder in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.recording === recorder else { return }
                self.stopRecording()
            }
        }, requestFrame: { [weak self] recorder in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.recording === recorder else { return }
                self.send(.resetVideo)
            }
        })
        updateSound()
        // A recording has to begin on a full frame, so ask for a new one.
        send(.resetVideo)
        onChange()
    }

    private func stopRecording() {
        guard let recorder = recording else { return }
        recording = nil
        updateSound()
        onChange()
        recorder.stop { [weak self] output in
            DispatchQueue.main.async { [weak self] in
                let file = output.files.first
                let message: String
                switch output.failure {
                case .tooSlow:
                    message = file == nil ? "Recording couldn’t keep up." : "Recording stopped early. Part saved."
                case .cannotSave:
                    message = file == nil ? "Could not save the recording." : "Only part of the recording was saved."
                case nil:
                    message = file == nil ? "Nothing was recorded" : "Recording saved"
                }
                self?.show(Notice(text: message, file: file))
            }
        }
    }

    // MARK: Files

    private nonisolated static let downloads = "/sdcard/Download"

    /// A picture from the Mac's clipboard. Android's clipboard only takes text
    /// from here, so the picture goes to the gallery, as the newest one.
    func receive(picture: Data) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("streamdroid-\(UUID().uuidString)", isDirectory: true)
        let file = folder.appendingPathComponent("Pasted \(Self.timestamp()).png")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try picture.write(to: file)
        } catch { return show(Notice(text: error.localizedDescription)) }
        receive(files: [file], folder: "/sdcard/Pictures/StreamDroid", cleanupDirectory: folder)
    }

    func receive(files: [URL], folder: String = "/sdcard/Download", cleanupDirectory: URL? = nil) {
        guard !files.isEmpty else {
            if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
            return
        }
        for (index, file) in files.enumerated() {
            pendingDrops.append((file, folder, index == files.count - 1 ? cleanupDirectory : nil))
        }
        guard transferTask == nil else { return }
        let serial = device.serial
        transferTask = Task { [weak self] in
            defer { self?.transferTask = nil }
            while let self, !self.pendingDrops.isEmpty {
                let item = self.pendingDrops.removeFirst()
                let file = item.file
                let name = file.lastPathComponent, isApp = file.pathExtension.lowercased() == "apk"
                let isPicture = item.folder != Self.downloads
                self.show(Notice(
                    text: isApp ? "Installing \(name)" : isPicture ? "Copying the picture" : "Copying \(name)",
                    isBusy: true))
                let error = await Task.detached { () -> Error? in
                    defer {
                        if let cleanup = item.cleanup {
                            try? FileManager.default.removeItem(at: cleanup)
                        }
                    }
                    do {
                        if isPicture { _ = try Adb.shell(serial, "mkdir -p \(item.folder)") }
                        try Adb.transfer(["-s", serial] + (isApp
                            ? ["install", "-r", file.path] : ["push", file.path, item.folder + "/"]))
                        return nil
                    } catch { return error }
                }.value
                if let error {
                    let lines = error.localizedDescription.split(separator: "\n").map(String.init)
                    let reason = lines.first { $0.contains("INSTALL_") } ?? lines.last ?? "Failed"
                    self.show(Notice(text: reason))
                    continue
                }
                if !isApp { self.send(.scanFile("\(item.folder)/\(name)")) }
                self.show(Notice(text: isApp ? "\(name) installed"
                    : isPicture ? "Picture saved in the phone's gallery" : "\(name) is in Downloads"))
            }
        }
    }

    func show(_ notice: Notice) {
        noticeID += 1
        let id = noticeID
        self.notice = notice
        guard !notice.isBusy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.noticeID == id else { return }
            self.notice = nil
        }
    }
}
