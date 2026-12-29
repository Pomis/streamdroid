import AVFoundation

/// Writes the phone's own video stream to an MP4, with no second encode.
final class Recorder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "streamdroid.recorder")
    private let base: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var format: CMFormatDescription?
    /// Written only when the next frame shows how long this one lasted.
    private var held: CMSampleBuffer?
    private var heldSince = Date()
    private var part = 0
    private var stopped = false
    private var files: [URL] = []

    init(base: URL) { self.base = base }

    func append(_ sample: CMSampleBuffer, isKey: Bool) {
        queue.async { [self] in
            guard !stopped, let sampleFormat = sample.formatDescription else { return }
            // One MP4 track has one picture size, so a turned phone starts a new file.
            if let format, !CMFormatDescriptionEqual(format, otherFormatDescription: sampleFormat) {
                finishPart {}
            }
            if writer == nil {
                guard isKey else { return }
                start(sampleFormat, at: sample.presentationTimeStamp)
            }
            if let held { write(held, lasting: sample.presentationTimeStamp - held.presentationTimeStamp) }
            held = sample
            heldSince = Date()
        }
    }

    func stop(_ completion: @escaping ([URL]) -> Void) {
        queue.async { [self] in
            stopped = true
            finishPart { completion(self.files) }
        }
    }

    private func start(_ format: CMFormatDescription, at time: CMTime) {
        part += 1
        let url = part == 1 ? base : base.deletingPathExtension()
            .appendingPathExtension("part \(part).mp4")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: time)
        self.writer = writer
        self.input = input
        self.format = format
        files.append(url)
    }

    private func write(_ sample: CMSampleBuffer, lasting duration: CMTime) {
        let timing = CMSampleTimingInfo(
            duration: duration, presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        guard let input, input.isReadyForMoreMediaData,
              let timed = try? CMSampleBuffer(copying: sample, withNewTiming: [timing]) else { return }
        input.append(timed)
    }

    private func finishPart(_ completion: @escaping () -> Void) {
        guard let writer, let input else { return completion() }
        // A still screen sends no frames, so the last one lasts until now.
        if let held {
            write(held, lasting: CMTime(
                seconds: max(0.02, Date().timeIntervalSince(heldSince)), preferredTimescale: 1_000_000))
        }
        held = nil
        input.markAsFinished()
        writer.finishWriting(completionHandler: completion)
        self.writer = nil
        self.input = nil
        format = nil
    }
}
