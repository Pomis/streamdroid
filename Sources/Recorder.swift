import AVFoundation
import os

/// Routes one reader to the current recording. Retiring a reader clears its
/// tap so a late callback cannot reach the next recording or connection.
final class RecorderTap: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Recorder?.none)
    /// Serialize delivery with detaching this tap. No old-panel samples
    /// can be enqueued after a display handoff has split the recording.
    func append(_ sample: CMSampleBuffer, isKey: Bool) {
        current.withLockUnchecked { $0?.append(sample, isKey: isKey) }
    }

    var recorder: Recorder? {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }
}

/// Writes the phone's own video stream to an MP4, with no second encode, and
/// its sound next to it. Both carry times from the same clock on the phone.
final class Recorder: @unchecked Sendable {
    // Saving outlives the phone window. Quitting must also wait for recordings
    // that were stopped by hand or by unplugging a phone just before Quit.
    private static let saves = DispatchGroup()

    static var isSaving: Bool { saves.wait(timeout: .now()) == .timedOut }

    static func whenSaved(_ completion: @escaping @MainActor @Sendable () -> Void) {
        saves.notify(queue: .main) { MainActor.assumeIsolated { completion() } }
    }

    enum Failure: Error { case tooSlow, cannotSave }
    struct Output {
        var files: [URL] = []
        var failure: Failure?
    }

    /// The readers must never wait for the disk, even while a rotated file closes.
    private let lock = NSLock()
    private var pendingBytes = 0
    private var pendingCount = 0
    private var accepting = true
    private let onFailure: @Sendable (Recorder) -> Void
    private let requestFrame: @Sendable (Recorder) -> Void
    private let queue = DispatchQueue(label: "streamdroid.recorder")
    private let base: URL
    let hasSound: Bool
    private var part: Part?
    private var count = 0
    /// Written only when the next frame shows how long this one lasted.
    private var held: CMSampleBuffer?
    private var heldSince = Date()
    private var stopped = false
    private var output = Output()

    init(base: URL, hasSound: Bool, onFailure: @escaping @Sendable (Recorder) -> Void,
         requestFrame: @escaping @Sendable (Recorder) -> Void) {
        self.onFailure = onFailure
        self.requestFrame = requestFrame
        self.base = base
        self.hasSound = hasSound
    }

    // Bound both the payload and the number of closures holding small packets.
    private func enqueue(bytes: Int, _ work: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }
        guard pendingCount < 2048, bytes <= 8 * 1024 * 1024 - pendingBytes else {
            accepting = false
            queue.async { self.fail(.tooSlow) }
            return
        }
        pendingCount += 1
        pendingBytes += bytes
        queue.async { [self] in
            if !stopped && output.failure == nil {
                work()
                if let failure = part?.failure { fail(failure) }
            }
            lock.lock()
            pendingCount -= 1
            pendingBytes -= bytes
            lock.unlock()
        }
    }

    private func fail(_ reason: Failure) {
        guard output.failure == nil else { return }
        output.failure = reason
        if !stopped { onFailure(self) }
    }

    func split() {
        enqueue(bytes: 0) { [self] in finishPart() }
    }

    func append(_ sample: CMSampleBuffer, isKey: Bool) {
        // The decoder finishes the compressed sample and all its attachments
        // before delivery. Only read it here and retime a copy on the queue.
        nonisolated(unsafe) let sample = sample
        enqueue(bytes: sample.totalSampleSize) { [self] in
            guard let format = sample.formatDescription else { return }
            // One MP4 track has one picture size, so a turned phone starts a new file.
            if let part, !CMFormatDescriptionEqual(part.format, otherFormatDescription: format) {
                finishPart()
                guard output.failure == nil else { return }
            }
            if part == nil {
                guard isKey else { return }
                start(format, at: sample.presentationTimeStamp)
            }
            if let held { part?.append(held, lasting: sample.presentationTimeStamp - held.presentationTimeStamp) }
            held = sample
            heldSince = Date()
        }
    }

    /// 16-bit stereo at 48 kHz, as the phone sends it.
    func append(sound: Data, pts: Int64) {
        guard hasSound else { return }
        enqueue(bytes: sound.count) { [self] in
            guard let part else { return }
            part.append(sound: sound, pts: pts)
            if part.needsFrame { requestFrame(self) }
        }
    }

    func stop(_ completion: @escaping @Sendable (Output) -> Void) {
        lock.lock()
        accepting = false
        lock.unlock()
        queue.async(group: Self.saves) { [self] in
            stopped = true
            finishPart()
            completion(output)
        }
    }

    private func start(_ format: CMFormatDescription, at time: CMTime) {
        count += 1
        let url = count == 1 ? base : (output.files.first ?? base).deletingPathExtension()
            .appendingPathExtension("part \(count).mp4")
        part = Part(url: url, format: format, start: time, hasSound: hasSound)
        if part == nil { fail(.cannotSave) }
    }

    private func finishPart() {
        guard let part else { return }
        // A still screen sends no frames, so the last one lasts until now.
        if let held {
            part.append(held, lasting: CMTime(
                seconds: max(0.02, Date().timeIntervalSince(heldSince)), preferredTimescale: 1_000_000))
        }
        held = nil
        self.part = nil
        if part.finish(), let saved = try? part.file.publish() {
            output.files.append(saved)
            if let failure = part.failure { fail(failure) }
        } else {
            fail(.cannotSave)
        }
    }
}

/// One MP4 file.
private final class Part {
    /// Samples wait here until the writer takes them. It holds one track back
    /// while the other is behind, as sound is ahead of a still screen.
    private final class Track {
        let input: AVAssetWriterInput
        private var waiting: [CMSampleBuffer] = []
        private var bytes = 0
        var isEmpty: Bool { waiting.isEmpty }
        var count: Int { waiting.count }

        init(_ input: AVAssetWriterInput) {
            self.input = input
            input.expectsMediaDataInRealTime = true
        }

        func push(_ sample: CMSampleBuffer) -> Recorder.Failure? {
            guard waiting.count < 4096, sample.totalSampleSize <= 12 * 1024 * 1024 - bytes else {
                return .tooSlow
            }
            bytes += sample.totalSampleSize
            waiting.append(sample)
            return nil
        }

        func drain() -> Bool {
            var taken = 0
            while taken < waiting.count, input.isReadyForMoreMediaData {
                let sample = waiting[taken]
                guard input.append(sample) else { return false }
                bytes -= sample.totalSampleSize
                taken += 1
            }
            if taken > 0 { waiting.removeFirst(taken) }
            return true
        }
    }

    private(set) var failure: Recorder.Failure?
    let file: StagedFile
    // A completely still phone can leave the writer waiting for video.
    // Ask for one picture only when audio actually starts to back up.
    private var requestedFrame = false
    var needsFrame: Bool {
        guard !requestedFrame, (sound?.count ?? 0) > 256,
              soundLength - samples(until: end) > Self.rate * 3 else { return false }
        requestedFrame = true
        return true
    }

    private static let rate = 48000
    private static let soundFormat: CMAudioFormatDescription? = {
        let stream = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        return try? CMAudioFormatDescription(audioStreamBasicDescription: stream)
    }()

    let format: CMFormatDescription
    private let writer: AVAssetWriter
    private let video: Track
    private let sound: Track?
    private let start: CMTime
    private var end: CMTime
    /// How much sound the file has so far, in samples.
    private var soundLength = 0

    init?(url: URL, format: CMFormatDescription, start: CMTime, hasSound: Bool) {
        guard let file = try? StagedFile(for: url),
              let writer = try? AVAssetWriter(outputURL: file.url, fileType: .mp4) else { return nil }
        self.file = file
        self.writer = writer
        self.format = format
        self.start = start
        end = start
        video = Track(AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format))
        writer.add(video.input)
        sound = hasSound ? Track(AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.rate,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ])) : nil
        if let sound { writer.add(sound.input) }
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: start)
    }

    func append(_ sample: CMSampleBuffer, lasting duration: CMTime) {
        guard failure == nil else { return }
        requestedFrame = false
        let timing = CMSampleTimingInfo(
            duration: duration, presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        guard let timed = try? CMSampleBuffer(copying: sample, withNewTiming: [timing]) else {
            failure = .cannotSave
            return
        }
        if let error = video.push(timed) {
            failure = error
            return
        }
        end = sample.presentationTimeStamp + duration
        // The picture must not wait for sound that does not come.
        if sound != nil {
            let behind = samples(until: end) - soundLength
            if behind > Self.rate * 4 { addSilence(behind - Self.rate * 3) }
        }
        drain()
    }

    func append(sound data: Data, pts: Int64) {
        guard sound != nil else { return }
        var data = data
        let place = samples(until: CMTime(value: pts, timescale: 1_000_000))
        let gap = place - soundLength
        // The phone's times wobble by a millisecond or two. Only move the sound
        // where it starts, and after a real break.
        if soundLength == 0 || abs(gap) > Self.rate / 10 {
            if gap > 0 { addSilence(gap) } else { data = data.dropFirst(-gap * 4) }
        }
        add(data)
        drain()
    }

    // Only the recorder queue waits here. Finish old parts before reporting
    // success, and give up if the disk stops accepting data.
    func finish() -> Bool {
        if sound != nil { addSilence(samples(until: end) - soundLength) }
        if failure == .cannotSave || end <= start {
            if writer.status == .writing { writer.cancelWriting() }
            return false
        }
        var open = [video, sound].compactMap { $0 }
        let deadline = DispatchTime.now() + 5
        while !open.isEmpty, writer.status == .writing {
            for track in open {
                guard track.drain(), DispatchTime.now() < deadline else {
                    writer.cancelWriting()
                    return false
                }
                if track.isEmpty { track.input.markAsFinished() }
            }
            open.removeAll { $0.isEmpty }
            if !open.isEmpty { usleep(5000) }
        }
        guard writer.status == .writing else { return false }
        writer.endSession(atSourceTime: end)
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        return done.wait(timeout: .now() + 10) == .success && writer.status == .completed
    }

    private func drain() {
        if writer.status != .writing || !video.drain() || sound?.drain() == false {
            failure = .cannotSave
        }
    }

    private func samples(until time: CMTime) -> Int {
        Int(((time - start).seconds * Double(Self.rate)).rounded())
    }

    private func addSilence(_ length: Int) {
        guard sound != nil else { return }
        var left = length
        while left > 0, failure == nil {
            let piece = min(left, Self.rate)
            add(Data(count: piece * 4))
            left -= piece
        }
    }

    private func add(_ data: Data) {
        let length = data.count / 4
        guard failure == nil, length > 0, let sound else { return }
        guard let format = Self.soundFormat,
              let block = try? CMBlockBuffer(length: length * 4, flags: .assureMemoryNow),
              (try? data.withUnsafeBytes({ try block.replaceDataBytes(with: UnsafeRawBufferPointer(rebasing: $0[..<(length * 4)])) })) != nil,
              let sample = try? CMSampleBuffer(
                dataBuffer: block, formatDescription: format, numSamples: length,
                presentationTimeStamp: start + CMTime(value: CMTimeValue(soundLength), timescale: CMTimeScale(Self.rate)),
                packetDescriptions: [])
        else {
            failure = .cannotSave
            return
        }
        failure = sound.push(sample)
        if failure == nil { soundLength += length }
    }
}
