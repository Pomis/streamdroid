import Foundation

/// One run of the scrcpy server on a phone, with its open sockets.
///
/// The wire format is internal to scrcpy and changes between versions, so
/// `version` must match the bundled `Resources/scrcpy-server`.
final class ServerLink: @unchecked Sendable {
    static let version = "5.2"

    let sockets: [AdbSocket]
    private let process: Process

    private init(sockets: [AdbSocket], process: Process) {
        self.sockets = sockets
        self.process = process
    }

    /// Blocks until the phone answers. Call it off the main thread.
    static func open(serial: String, options: [String], sockets count: Int) throws -> ServerLink {
        guard let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) else {
            throw AdbError(message: "The phone helper is missing from the app.")
        }
        let id = String(format: "%08x", UInt32.random(in: 0...0x7fff_ffff))
        // Our own file name: the server deletes its file when it starts, and a
        // scrcpy run from the terminal uses the default name.
        let remote = "/data/local/tmp/streamdroid-\(id).jar"
        try Adb.run(["-s", serial, "push", server.path, remote])

        let log = LogTail()
        let process = try Adb.process(
            ["-s", serial, "shell", "CLASSPATH=\(remote)", "app_process", "/",
             "com.genymobile.scrcpy.Server", version,
             "scid=\(id)", "log_level=info", "tunnel_forward=true"] + options)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { log.append(data) }
        }
        try process.run()

        var opened: [AdbSocket] = []
        do {
            let deadline = Date().addingTimeInterval(12)
            while opened.isEmpty {
                guard process.isRunning, Date() < deadline else {
                    throw AdbError(message: log.failure ?? "The phone did not answer.")
                }
                // The server needs a moment before it listens.
                if let socket = try? AdbSocket(serial: serial, service: "localabstract:scrcpy_\(id)"),
                   (try? socket.read(1)) != nil {
                    opened.append(socket)
                } else {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            while opened.count < count {
                opened.append(try AdbSocket(serial: serial, service: "localabstract:scrcpy_\(id)"))
            }
            _ = try opened[0].read(64) // the phone's name, which we already know
        } catch {
            opened.forEach { $0.close() }
            if process.isRunning { process.terminate() }
            throw error
        }
        return ServerLink(sockets: opened, process: process)
    }

    func close() {
        sockets.forEach { $0.close() }
        // The server stops by itself and restores what it changed on the phone.
        // Only kill our side if it is still there later.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { process.terminate() }
        }
    }
}

private final class LogTail: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ data: Data) {
        lock.lock()
        text = String((text + String(decoding: data, as: UTF8.self)).suffix(4000))
        lock.unlock()
    }

    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        let lines = text.split(separator: "\n").map(String.init)
        return (lines.last { $0.contains("ERROR") } ?? lines.last)?
            .replacingOccurrences(of: "[server] ERROR: ", with: "")
    }
}

/// The 12-byte header in front of every packet.
enum StreamPacket {
    case size(width: Int, height: Int)
    case config(Data)
    case media(Data, pts: Int64, isKey: Bool)

    static func read(from socket: AdbSocket) throws -> StreamPacket {
        let header = [UInt8](try socket.read(12))
        let first = header[0..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let last = header[8..<12].reduce(0) { $0 << 8 | Int($1) }
        if first >> 63 == 1 {
            return .size(width: Int(first & 0xffff_ffff), height: last)
        }
        let payload = try socket.read(last)
        if first >> 62 & 1 == 1 { return .config(payload) }
        return .media(payload, pts: Int64(first & (1 << 61 - 1)), isKey: first >> 61 & 1 == 1)
    }
}
