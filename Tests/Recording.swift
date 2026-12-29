import AVFoundation
import os

// Replays a second of H.264 through the real decoder and recorder, without a phone.
@main
struct RecordingTest {
    static func main() async throws {
        let args = CommandLine.arguments
        let input = URL(fileURLWithPath: args[1])
        if args[3] == "lifecycle" {
            try await RecordingLifecycle.check(portrait: input, landscape: URL(fileURLWithPath: args[4]),
                                               destination: URL(fileURLWithPath: args[2]))
            return
        }
        let asset = AVURLAsset(url: input)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        precondition(reader.startReading())
        let prefix: [UInt8] = [0, 0, 0, 1]
        var config = Data(), packets: [Data] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let format = sample.formatDescription, let data = sample.dataBuffer else { continue }
            if config.isEmpty {
                for index in 0...1 {
                    var bytes: UnsafePointer<UInt8>?
                    var length = 0
                    precondition(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &bytes,
                        parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr)
                    config.append(contentsOf: prefix)
                    config.append(bytes!, count: length)
                }
            }
            var packet = try data.dataBytes()
            var offset = 0
            while offset < packet.count {
                let length = packet[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
                packet.replaceSubrange(offset..<(offset + 4), with: prefix)
                offset += length + 4
            }
            packets.append(packet)
        }
        precondition(packets.count == 60)
        let mode = args[3]
        let url = URL(fileURLWithPath: args[2])
        let overflow = mode == "queue" || mode == "track"
        let audio = mode == "audio" || mode == "still" || overflow
        let interrupted = DispatchSemaphore(value: 0)
        let refresh = OSAllocatedUnfairLock(initialState: false)
        let recorder = Recorder(base: url, hasSound: audio, onFailure: { _ in interrupted.signal() },
                                requestFrame: { _ in refresh.withLock { $0 = true } })
        let decoder = VideoDecoder()
        let frameCount = OSAllocatedUnfairLock(initialState: 0)
        let screenshots = ScreenshotSource()
        decoder.onFrame = { screenshots.update($0); frameCount.withLock { $0 += 1 } }
        decoder.onSample = { recorder.append($0, isKey: $1) }
        decoder.configure(config)
        let start = DispatchTime.now().uptimeNanoseconds
        let cpu = clock()
        var times: [Double] = []
        let seconds = Int(args[4])!
        let silence = Data(count: 800 * 4)
        for i in 0..<(seconds * 60) {
            let pts = Int64(i) * 1_000_000 / 60 + (mode == "late" && i > 0 ? 1_800_000_000 : 0)
            let needsFrame = refresh.withLock { requested in
                defer { requested = false }
                return requested
            }
            if mode != "still" || i == 0 || needsFrame {
                let before = DispatchTime.now().uptimeNanoseconds
                let index = mode == "still" ? 0 : i % 60
                decoder.decode(packets[index], pts: pts, isKey: index == 0)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - before) / 1e6)
            }
            if audio { recorder.append(sound: silence, pts: pts) }
            let target = start + UInt64(i + 1) * 1_000_000_000 / 60
            let now = DispatchTime.now().uptimeNanoseconds
            if target > now { usleep(UInt32((target - now) / 1000)) }
        }
        if overflow {
            // Exceed the ingress cap with one large packet, or the writer cap
            // with a timestamp gap that would require 90 seconds of silence.
            let bytes = mode == "queue" ? Data(count: 9 * 1024 * 1024) : silence
            recorder.append(sound: bytes, pts: Int64(seconds + 90) * 1_000_000)
            precondition(interrupted.wait(timeout: .now() + 2) == .success)
        }
        let result = await withCheckedContinuation { continuation in
            recorder.stop { continuation.resume(returning: $0) }
        }
        precondition(result.failure == (overflow ? .tooSlow : nil) && result.files == [url])
        precondition(interrupted.wait(timeout: .now()) == .timedOut)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let usage = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
        var stats = rusage()
        getrusage(RUSAGE_SELF, &stats)
        times.sort()
        let frames = frameCount.withLock { $0 }
        print(String(format: "%@ %d frames, CPU %.2f%% of one core, peak RSS %.1f MiB, decode p95 %.2f ms, %.2f s",
                     mode, frames, usage * 100 / elapsed, Double(stats.ru_maxrss) / 1048576,
                     times[times.count * 95 / 100], elapsed))
        precondition(frames == times.count)
        if mode == "still" { try Screenshots.check(screenshots) }
        let saved = AVURLAsset(url: url)
        let videoCount = try await saved.loadTracks(withMediaType: .video).count
        let audioTracks = try await saved.loadTracks(withMediaType: .audio)
        let duration = try await saved.load(.duration).seconds
        precondition(videoCount == 1 && audioTracks.count == (audio ? 1 : 0))
        precondition(abs(duration - Double(seconds + (mode == "late" ? 1800 : 0))) < 0.15)
        if let track = audioTracks.first {
            let sound = try await track.load(.timeRange)
            precondition(abs(sound.duration.seconds - duration) < 0.1)
        }
    }
}
