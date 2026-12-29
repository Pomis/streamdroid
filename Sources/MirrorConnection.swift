import CoreVideo
import Foundation

/// One attempt to mirror a phone. Each connection owns its reader, input
/// channel and capture sources so late callbacks cannot enter a new session.
@MainActor
final class MirrorConnection {
    let screenshots = ScreenshotSource()
    let tap = RecorderTap()
    private let startup = AdbOperation(timeout: 12)
    private var link: ServerLink?
    private var control: ControlChannel?

    init(serial: String, displayID: Int, recorder: Recorder?, onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
         onSize: @escaping @MainActor @Sendable (CGSize) -> Void,
         onClipboard: @escaping @MainActor @Sendable (String) -> Void,
         onEnd: @escaping @MainActor @Sendable (Error) -> Void) {
        tap.recorder = recorder
        let failed: @MainActor @Sendable (Error) -> Void = { [startup] error in
            if !startup.isCancelled { onEnd(error) }
        }
        Thread { [weak self, startup, tap, screenshots] in
            do {
                let link = try ServerLink.open(
                    serial: serial, options: ["audio=false", "video_bit_rate=16000000", "keep_active=true", "display_id=\(displayID)"],
                    stream: .video, startup: startup)
                DispatchQueue.main.async { [weak self] in
                    guard let self, !startup.isCancelled else { return link.close() }
                    self.link = link
                    if let socket = link.control {
                        self.control = ControlChannel(socket: socket, onClipboard: { text in
                            if !startup.isCancelled { onClipboard(text) }
                        }, onFailure: failed)
                    }
                }
                let decoder = VideoDecoder()
                decoder.onFrame = { image in
                    guard !startup.isCancelled else { return }
                    screenshots.update(image)
                    onFrame(image)
                }
                decoder.onSample = { tap.append($0, isKey: $1) }
                decoder.onNeedsKeyframe = { [weak self] in
                    DispatchQueue.main.async { [weak self] in try? self?.send(.resetVideo) }
                }

                // A size header alone does not mean we have a picture. Allow
                // indefinite idle time only after decoding the first frame.
                var waiting: AdbOperation? = startup
                var size: CGSize?
                while true {
                    switch try StreamPacket.read(from: link.media, stream: .video, startup: waiting) {
                    case let .size(width, height):
                        screenshots.update(nil)
                        size = CGSize(width: width, height: height)
                        if waiting == nil { waiting = AdbOperation() }
                    case let .config(data):
                        decoder.configure(data)
                    case let .media(data, pts, isKey):
                        decoder.decode(data, pts: pts, isKey: isKey)
                        if waiting != nil, let size, screenshots.hasFrame {
                            waiting = nil
                            DispatchQueue.main.async {
                                if !startup.isCancelled { onSize(size) }
                            }
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async { failed(error) }
            }
        }.start()
    }

    func send(_ message: ControlMessage) throws {
        try control?.send(message.encode())
    }

    func close() {
        startup.cancel()
        tap.recorder = nil
        if let link, let control {
            control.drain { link.close() }
        } else {
            link?.close()
        }
        control = nil
        link = nil
    }
}
