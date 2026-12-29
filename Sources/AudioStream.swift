import AVFoundation

/// Plays the phone's sound on the Mac. It is its own server run, so sound can
/// be switched on and off without touching the picture.
final class AudioStream: @unchecked Sendable {
    private let link: ServerLink
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var queuedFrames = 0
    private var stopped = false
    private static let rate = 48000.0

    /// Blocks until the phone answers.
    init(serial: String, onEnd: @escaping () -> Void) throws {
        link = try ServerLink.open(
            serial: serial, options: ["video=false", "control=false", "audio_codec=raw"], sockets: 1)
        do {
            let codec = [UInt8](try link.sockets[0].read(4))
            guard codec != [0, 0, 0, 0], codec != [0, 0, 0, 1] else {
                throw AdbError(message: "This phone cannot share its sound. It needs Android 11 or later.")
            }
            let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2)!
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.play()
            Thread { [weak self, socket = link.sockets[0]] in
                while let packet = try? StreamPacket.read(from: socket) {
                    if case let .media(data, _, _) = packet { self?.play(data, format) }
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
        player.stop()
        engine.stop()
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
