import AppKit
import AVFoundation
import Observation
import UniformTypeIdentifiers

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
    private(set) var videoSize = CGSize.zero
    private(set) var notice: Notice?
    private(set) var isRecording = false
    private(set) var hasSound = false
    private(set) var isDisplayOff = false

    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored var onResize: (CGSize) -> Void = { _ in }
    /// Takes clipboard text from the phone only while its window is in use.
    @ObservationIgnored var acceptsClipboard: () -> Bool = { false }
    /// Called on the reader thread.
    @ObservationIgnored var onFrame: @Sendable (CVPixelBuffer) -> Void = { _ in }

    #if DEBUG
    /// Tells the test driver that a decoded frame arrived.
    @ObservationIgnored nonisolated(unsafe) var onFrameProbe: (() -> Void)?
    #endif

    @ObservationIgnored private var link: ServerLink?
    @ObservationIgnored private let macSound = SoundSource()
    @ObservationIgnored private let recordedSound = SoundSource()
    @ObservationIgnored private let tap = RecorderTap()
    @ObservationIgnored private let controlQueue = DispatchQueue(label: "streamdroid.control")
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var liveSince: Date?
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
        run += 1
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(.resetVideo) }
            }
        }
        let run = run, serial = device.serial, onFrame = onFrame, tap = tap
        set(.connecting)
        Thread { [weak self] in
            do {
                let link = try ServerLink.open(
                    serial: serial,
                    options: ["audio=false", "video_bit_rate=16000000", "keep_active=true"], sockets: 2)
                DispatchQueue.main.async {
                    guard let self, self.run == run else { return link.close() }
                    self.link = link
                }
                let video = link.sockets[0], control = link.sockets[1]
                Thread { [weak self] in Self.readMessages(control) { self?.receive($0) } }.start()

                _ = try video.read(4) // codec, always the H.264 we asked for
                let decoder = VideoDecoder()
                decoder.onFrame = onFrame
                decoder.onNeedsKeyframe = { [weak self] in
                    DispatchQueue.main.async { self?.send(.resetVideo) }
                }
                #if DEBUG
                decoder.onFrame = { onFrame($0); self?.onFrameProbe?() }
                #endif
                decoder.onSample = { tap.recorder?.append($0, isKey: $1) }
                while true {
                    switch try StreamPacket.read(from: video) {
                    case let .size(width, height):
                        DispatchQueue.main.async {
                            guard let self, self.run == run else { return }
                            self.videoSize = CGSize(width: width, height: height)
                            self.liveSince = self.liveSince ?? Date()
                            self.onResize(self.videoSize)
                            self.set(.live)
                        }
                    case let .config(data): decoder.configure(data)
                    case let .media(data, pts, isKey): decoder.decode(data, pts: pts, isKey: isKey)
                    }
                }
            } catch {
                DispatchQueue.main.async { self?.ended(run, error) }
            }
        }.start()
    }

    func close() {
        run += 1
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        typing.clear()
        stopRecording()
        macSound.stop()
        recordedSound.stop()
        link?.close()
        link = nil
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
        hasSound = false
        isDisplayOff = false
        liveSince = nil
        set(state)
    }

    private func ended(_ run: Int, _ error: Error) {
        guard self.run == run else { return }
        // A link that worked for a while is worth another try. One that never
        // worked would only fail again.
        let retry = liveSince.map { Date().timeIntervalSince($0) > 5 } ?? false
        drop(to: retry ? .connecting : .failed(error.localizedDescription))
        guard retry else { return }
        let dropped = self.run
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.run == dropped, self.state == .connecting else { return }
            self.connect()
        }
    }

    private func set(_ state: State) {
        self.state = state
        onChange()
    }

    // MARK: Control

    func send(_ message: ControlMessage) {
        guard state == .live, let socket = link?.sockets[1] else { return }
        controlQueue.async { try? socket.write(message.data) }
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

    private nonisolated static func readMessages(
        _ socket: AdbSocket, _ receive: @escaping @MainActor (String) -> Void
    ) {
        while let type = try? socket.read(1).first {
            guard let head = try? socket.read(type == 1 ? 8 : 4) else { return }
            guard type == 0 else { continue }
            let length = head.reduce(0) { $0 << 8 | Int($1) }
            guard let data = try? socket.read(length) else { return }
            DispatchQueue.main.async { receive(String(decoding: data, as: UTF8.self)) }
        }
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
        hasSound.toggle()
        updateSound()
        onChange()
    }

    func toggleRecordedSound() {
        RecordedSound.toggle()
        updateSound()
    }

    private var recordsSound: Bool { RecordedSound.isOn && device.sharesSound }

    /// Starts and stops the sound to match what is wanted now. The Mac plays
    /// what the phone would play, at the phone's volume. A recording gets its
    /// own copy at full volume, or shares the Mac's before Android 13.
    private func updateSound() {
        let tap = tap, serial = device.serial, both = device.playsWhileSharing
        let record: @Sendable (Data, Int64) -> Void = { tap.recorder?.append(sound: $0, pts: $1) }
        let nowhere: @Sendable (Data, Int64) -> Void = { _, _ in }
        let recording = isRecording && recordsSound && (both || !hasSound)
        if !recording { recordedSound.stop() }
        if hasSound {
            macSound.start(serial: serial, plays: true, phoneKeepsPlaying: false,
                           onSound: both ? nowhere : record) { [weak self] error in
                guard let self else { return }
                self.hasSound = false
                if let error { self.show(Notice(text: error.localizedDescription)) }
                self.updateSound()
                self.onChange()
            }
        } else {
            macSound.stop()
        }
        if recording {
            recordedSound.start(serial: serial, plays: false, phoneKeepsPlaying: both, onSound: record) {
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

    /// Full resolution and lossless, straight from the phone, not a video frame.
    func takeScreenshot() {
        let serial = device.serial, url = captureURL("png")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () -> Data in
                let data = try Adb.run(["-s", serial, "exec-out", "screencap", "-p"])
                guard data.starts(with: [0x89, 0x50, 0x4e, 0x47]) else {
                    throw AdbError(message: "The phone did not return a picture.")
                }
                try data.write(to: url)
                return data
            }
            DispatchQueue.main.async {
                switch result {
                case let .success(data):
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(data, forType: .png)
                    self?.show(Notice(text: "Screenshot copied and saved", file: url))
                case let .failure(error): self?.show(Notice(text: error.localizedDescription))
                }
            }
        }
    }

    func toggleRecording() {
        if isRecording { return stopRecording() }
        guard state == .live else { return }
        tap.recorder = Recorder(base: captureURL("mp4"), hasSound: recordsSound, onFailure: { [weak self] recorder in
            DispatchQueue.main.async {
                guard let self, self.tap.recorder === recorder else { return }
                self.stopRecording()
            }
        }, requestFrame: { [weak self] recorder in
            DispatchQueue.main.async {
                guard let self, self.tap.recorder === recorder else { return }
                self.send(.resetVideo)
            }
        })
        isRecording = true
        updateSound()
        // A recording has to begin on a full frame, so ask for a new one.
        send(.resetVideo)
        onChange()
    }

    private func stopRecording() {
        guard let recorder = tap.recorder else { return }
        tap.recorder = nil
        isRecording = false
        updateSound()
        onChange()
        recorder.stop { [weak self] output in
            DispatchQueue.main.async {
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
                        try Adb.run(["-s", serial] + (isApp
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

/// Hands compressed frames from the reader thread to the current recording.
final class RecorderTap: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Recorder?
    var recorder: Recorder? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}
