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
        serial: String, plays: Bool, phoneKeepsPlaying: Bool, startup: AdbOperation,
        onSound: @escaping @Sendable (Data, Int64) -> Void, onEnd: @escaping @Sendable () -> Void
    ) throws {
        link = try ServerLink.open(
            serial: serial, options: ["video=false", "control=false", "audio_codec=raw"]
                + (phoneKeepsPlaying ? ["audio_source=playback", "audio_dup=true"] : []),
            stream: .audio, startup: startup)
        engine = plays ? AVAudioEngine() : nil
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2)!
            if let engine {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                try engine.start()
                player.play()
            }
            Thread { [weak self, socket = link.media] in
                while let packet = try? StreamPacket.read(from: socket, stream: .audio) {
                    guard case let .media(data, pts, _) = packet else { continue }
                    guard self?.isStopped == false else { break }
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
    private var attempt: AdbOperation?
    private var tap = RecorderTap()

    /// `failed` is called when the phone refuses, or stops by itself.
    func start(
        serial: String, plays: Bool, phoneKeepsPlaying: Bool,
        recorder: Recorder?, failed: @escaping @MainActor @Sendable (Error?) -> Void
    ) {
        // Android 11–12 can begin recording an already-playing stream.
        tap.recorder = recorder
        guard attempt == nil else { return }
        let tap = tap
        let startup = AdbOperation(timeout: 12)
        attempt = startup
        let end: @Sendable (Error?) -> Void = { error in
            DispatchQueue.main.async {
                guard self.attempt === startup else { return }
                self.stop()
                failed(error)
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let stream = try AudioStream(
                    serial: serial, plays: plays, phoneKeepsPlaying: phoneKeepsPlaying, startup: startup,
                    onSound: { tap.recorder?.append(sound: $0, pts: $1) }, onEnd: { end(nil) })
                DispatchQueue.main.async {
                    guard self.attempt === startup else { return stream.stop() }
                    self.stream = stream
                }
            } catch { end(error) }
        }
    }

    func stop() {
        guard let attempt else { return }
        tap.recorder = nil
        tap = RecorderTap()
        attempt.cancel()
        self.attempt = nil
        stream?.stop()
        stream = nil
    }
}
