import AVFoundation
import os

/// Use actual compressed samples of two sizes to exercise segment rollover,
/// simultaneous same-name recordings, and the same save barrier used on Quit.
enum RecordingLifecycle {
    static func check(portrait: URL, landscape: URL, destination: URL) async throws {
        func makeRecorder(sound: Bool) -> Recorder {
            Recorder(base: destination, hasSound: sound, onFailure: { _ in fatalError("Recording failed") },
                     requestFrame: { _ in })
        }
        let first = makeRecorder(sound: false)
        let second = makeRecorder(sound: true)
        let one = RecorderTap(), two = RecorderTap()
        one.recorder = first
        two.recorder = second
        try await append(portrait, to: [one, two])
        // A new display can have the same size but a different video clock.
        one.recorder = nil
        first.split()
        let replacement = RecorderTap()
        replacement.recorder = first
        try await append(portrait, to: [one, replacement])
        try await append(landscape, to: [replacement])

        // One phone disconnects just before Quit. Its window is already gone
        // when the second recorder stops. Hold its completion until registered.
        let release = DispatchSemaphore(value: 0)
        let results = OSAllocatedUnfairLock(initialState: [Recorder.Output]())
        replacement.recorder = nil
        first.stop { output in
            precondition(release.wait(timeout: .now() + 5) == .success)
            results.withLock { $0.append(output) }
        }
        two.recorder = nil
        second.stop { output in results.withLock { $0.append(output) } }
        precondition(Recorder.isSaving)
        await withCheckedContinuation { continuation in
            Recorder.whenSaved { continuation.resume() }
            release.signal()
        }

        let outputs = results.withLock { $0 }
        precondition(!Recorder.isSaving && one.recorder == nil && two.recorder == nil)
        precondition(outputs.allSatisfy { $0.failure == nil })
        precondition(outputs.map { $0.files.count }.sorted() == [1, 3])
        precondition(Set(outputs.flatMap(\.files)).count == 4)
        for output in outputs {
            for (index, url) in output.files.enumerated() {
                let asset = AVURLAsset(url: url)
                let video = try await asset.loadTracks(withMediaType: .video).first!
                let size = try await video.load(.naturalSize)
                let audio = try await asset.loadTracks(withMediaType: .audio)
                let duration = try await asset.load(.duration).seconds
                precondition(size.width == (index < 2 ? 1080 : 1920))
                precondition(audio.count == (output.files.count == 1 ? 1 : 0))
                precondition(abs(duration - 1) < 0.15)
            }
        }
        print("Quit with pending saves, simultaneous captures, audio isolation, panel switch and rotation passed")
    }

    private static func append(_ url: URL, to taps: [RecorderTap]) async throws {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        precondition(reader.startReading())
        let sound = Data(count: 800 * 4)
        var frame = 0
        while let sample = output.copyNextSampleBuffer() {
            guard sample.dataBuffer != nil else { continue } // skip timing markers
            for tap in taps {
                tap.append(sample, isKey: frame == 0)
                tap.recorder?.append(sound: sound, pts: Int64(frame) * 1_000_000 / 60)
            }
            frame += 1
        }
        precondition(frame == 60 && reader.status == .completed)
    }
}
