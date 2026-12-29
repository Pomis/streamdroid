import Foundation
import os

/// One event subscription per mirrored phone. A fold can replace the display
/// scrcpy is watching. Changes to the same display stay on the original stream.
final class DisplayObserver: Sendable {
    private let startup = AdbOperation(timeout: 3)
    private let stream = OSAllocatedUnfairLock(initialState: AdbSocket?.none)

    init(serial: String, onDisplay: @escaping @MainActor @Sendable (Int) -> Void) {
        Thread { [startup, stream] in
            var selected: Int?
            func select(_ id: Int) {
                guard selected != id else { return }
                selected = id
                DispatchQueue.main.async {
                    if !startup.isCancelled { onDisplay(id) }
                }
            }
            defer { stream.withLock { $0 = nil } }
            do {
                guard let dex = Bundle.main.url(forResource: "displays", withExtension: "dex") else {
                    return select(0)
                }
                let socket = try Self.open(serial: serial, dex: dex, startup: startup)
                stream.withLock { $0 = socket }
                try startup.check()
                while !startup.isCancelled {
                    let packet = try socket.read(8, operation: selected == nil ? startup : nil)
                    guard packet.starts(with: "SDP1".utf8) else {
                        throw AdbError(message: "Invalid display update.")
                    }
                    let id = packet.suffix(4).reduce(Int32(0)) { ($0 << 8) | Int32($1) }
                    // -1 means asleep or ambiguous. Keep the current panel.
                    if id >= 0 { select(Int(id)) }
                    else if selected == nil { select(0) }
                }
            } catch {
                // Older Android versions and vendors may restrict observation.
                // This must never prevent ordinary default-display mirroring.
                if selected == nil { select(0) }
            }
        }.start()
    }

    private static func open(serial: String, dex: URL, startup: AdbOperation) throws -> AdbSocket {
        let path = "/data/local/tmp/streamdroid-\(UUID().uuidString).dex"
        do {
            _ = try Adb.run(Adb.process(["-s", serial, "push", dex.path, path]), operation: startup)
            let command = "chmod 400 \(path) && CLASSPATH=\(path) app_process / dev.pomisoft.streamdroid.DisplayObserver \(path)"
            return try AdbSocket(serial: serial, service: "exec:(\(command); rm -f \(path)) 2>/dev/null",
                                 operation: startup)
        } catch {
            // Cancellation can race with the push before the helper removes itself.
            _ = try? Adb.run(Adb.process(["-s", serial, "shell", "rm", "-f", path]),
                             operation: AdbOperation(timeout: 1))
            throw error
        }
    }

    func close() {
        startup.cancel()
        stream.withLock { $0?.close() }
    }

    deinit { close() }
}
