import AVFoundation

/// The phone's sound, for the Mac's speakers or for a recording. It is its own
/// server run, so sound can be switched on and off without touching the picture.
final class AudioStream: @unchecked Sendable {
    private let link: ServerLink
    /// Only when the Mac plays the sound.
    private let engine: AVAudioEngine?
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var queuedFrames = 0
    private var stopped = false
    private static let rate = 48000.0

    /// Blocks until the phone answers. The phone goes quiet meanwhile, unless
    /// `phoneKeepsPlaying`, which needs Android 13.
    init(
        serial: String, plays: Bool, phoneKeepsPlaying: Bool,
        onSound: @escaping @Sendable (Data, Int64) -> Void, onEnd: @escaping () -> Void
    ) throws {
        link = try ServerLink.open(
            serial: serial, options: ["video=false", "control=false", "audio_codec=raw"]
                + (phoneKeepsPlaying ? ["audio_source=playback", "audio_dup=true"] : []), sockets: 1)
        engine = plays ? AVAudioEngine() : nil
        do {
            let codec = [UInt8](try link.sockets[0].read(4))
            guard codec != [0, 0, 0, 0], codec != [0, 0, 0, 1] else {
                throw AdbError(message: "This phone cannot share its sound. It needs Android 11 or later.")
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2)!
            if let engine {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                try engine.start()
                player.play()
            }
            Thread { [weak self, socket = link.sockets[0]] in
                while let packet = try? StreamPacket.read(from: socket) {
                    guard case let .media(data, pts, _) = packet else { continue }
                    onSound(data, pts)
                    if plays { self?.play(data, format) }
                }
                if self?.isStopped == false { onEnd() }
            }.start()
        } catch {
            link.close()
            throw error
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        link.close()
        if let engine {
            player.stop()
            engine.stop()
        }
    }

    private func play(_ data: Data, _ format: AVAudioFormat) {
        let frames = data.count / 4
        lock.lock()
        let late = Double(queuedFrames) / Self.rate > 0.15
        if !late { queuedFrames += frames }
        lock.unlock()
        // Drop sound instead of letting it fall behind the picture.
        guard !late, frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for channel in 0..<2 {
                let out = buffer.floatChannelData![channel]
                for i in 0..<frames { out[i] = Float(Int16(littleEndian: samples[i * 2 + channel])) / 32768 }
            }
        }
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedFrames -= frames
            self.lock.unlock()
        }
    }
}

/// A sound that can be switched on and off faster than the phone answers.
@MainActor
final class SoundSource {
    private var stream: AudioStream?
    private var isOn = false
    private var run = 0

    /// `failed` is called when the phone refuses, or stops by itself.
    func start(
        serial: String, plays: Bool, phoneKeepsPlaying: Bool,
        onSound: @escaping @Sendable (Data, Int64) -> Void, failed: @escaping @MainActor (Error?) -> Void
    ) {
        guard !isOn else { return }
        isOn = true
        run += 1
        let id = run
        let end: @Sendable (Error?) -> Void = { error in
            DispatchQueue.main.async {
                guard self.run == id, self.isOn else { return }
                self.stop()
                failed(error)
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let stream = try AudioStream(
                    serial: serial, plays: plays, phoneKeepsPlaying: phoneKeepsPlaying,
                    onSound: onSound, onEnd: { end(nil) })
                DispatchQueue.main.async {
                    guard self.run == id, self.isOn else { return stream.stop() }
                    self.stream = stream
                }
            } catch { end(error) }
        }
    }

    func stop() {
        isOn = false
        stream?.stop()
        stream = nil
    }
}
