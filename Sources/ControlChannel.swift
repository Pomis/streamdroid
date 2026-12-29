import Foundation

/// One ordered writer per connection. Never discard an arbitrary key-up or
/// finger-up event: if the phone stops taking input, reconnect the session.
@MainActor
final class ControlChannel {
    private let socket: AdbSocket
    private let queue = DispatchQueue(label: "streamdroid.control")
    private let onFailure: @MainActor @Sendable (Error) -> Void
    private var pendingBytes = 0
    private var pendingCount = 0

    init(socket: AdbSocket, onClipboard: @escaping @MainActor @Sendable (String) -> Void,
         onFailure: @escaping @MainActor @Sendable (Error) -> Void) {
        self.socket = socket
        self.onFailure = onFailure
        Thread {
            do {
                while true {
                    if let text = try Self.readClipboard(from: socket) {
                        // Backpressure on this reader only, never on the video thread.
                        DispatchQueue.main.sync { onClipboard(text) }
                    }
                }
            } catch {
                DispatchQueue.main.async { onFailure(error) }
            }
        }.start()
    }

    func send(_ data: Data) {
        guard pendingCount < 512, pendingBytes + data.count <= 1024 * 1024 else {
            return onFailure(AdbError(message: "The phone stopped responding to input."))
        }
        pendingCount += 1
        pendingBytes += data.count
        queue.async { [weak self, socket] in
            let result = Result { try socket.write(data) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingCount -= 1
                self.pendingBytes -= data.count
                if case let .failure(error) = result { self.onFailure(error) }
            }
        }
    }

    /// Allow final finger-up messages to reach the old panel before
    /// closing. A stalled writer must not hold the connection indefinitely.
    func drain(then finish: @escaping @Sendable () -> Void) {
        guard pendingCount > 0 else { return finish() }
        queue.async(execute: finish)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [socket] in socket.close() }
    }

    nonisolated static func readClipboard(from socket: AdbSocket) throws -> String? {
        let type = try socket.read(1)[0]
        let operation = AdbOperation()
        switch type {
        case 0:
            let size = try socket.read(4, operation: operation).reduce(0) { $0 << 8 | Int($1) }
            guard size <= ControlMessage.maxSize - 5 else {
                throw AdbError(message: "The phone sent an oversized clipboard message.")
            }
            return String(decoding: try socket.read(size, operation: operation), as: UTF8.self)
        case 1:
            _ = try socket.read(8, operation: operation) // clipboard acknowledgement
            return nil
        default:
            throw AdbError(message: "The phone sent an unexpected control message.")
        }
    }
}
