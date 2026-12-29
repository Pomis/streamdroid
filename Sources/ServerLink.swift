import Foundation

/// One run of the scrcpy server on a phone, with its open sockets.
///
/// The wire format is internal to scrcpy and changes between versions, so
/// `version` must match the bundled `Resources/scrcpy-server`.
final class ServerLink: Sendable {
    enum Stream { case video, audio }
    static let version = "5.2"

    let media: AdbSocket
    let control: AdbSocket?
    private let process: Process

    private init(media: AdbSocket, control: AdbSocket?, process: Process) {
        self.media = media
        self.control = control
        self.process = process
    }

    /// Blocks until the phone answers. Call it off the main thread.
    static func open(serial: String, options: [String], stream: Stream, startup: AdbOperation) throws -> ServerLink {
        guard let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) else {
            throw AdbError(message: "The phone helper is missing from the app.")
        }
        let id = String(format: "%08x", UInt32.random(in: 0...0x7fff_ffff))
        // Our own file name: the server deletes its file when it starts, and a
        // scrcpy run from the terminal uses the default name.
        let remote = "/data/local/tmp/streamdroid-\(id).jar"
        _ = try Adb.run(Adb.process(["-s", serial, "push", server.path, remote]), operation: startup)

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
        try startup.check()
        try process.run()

        func connect() throws -> AdbSocket {
            try AdbSocket(serial: serial, service: "localabstract:scrcpy_\(id)", operation: startup)
        }

        do {
            // The first service connection can be refused until app_process
            // begins listening. After the dummy byte, errors are terminal.
            let media: AdbSocket
            while true {
                try startup.check()
                guard process.isRunning else { throw AdbError(message: log.failure ?? "The phone did not answer.") }
                if let socket = try? connect(), (try? socket.read(1, operation: startup)) != nil {
                    media = socket
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let control = stream == .video ? try connect() : nil
            _ = try media.read(64, operation: startup) // phone name
            let codec = try media.read(4, operation: startup)
            switch stream {
            case .video:
                guard codec == Data("h264".utf8) else { throw AdbError(message: "The phone could not start H.264 video.") }
            case .audio:
                guard codec == Data([0, 0x72, 0x61, 0x77]) else {
                    throw AdbError(message: "This phone cannot share its sound. It needs Android 11 or later.")
                }
            }
            return ServerLink(media: media, control: control, process: process)
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    func close() {
        media.close()
        control?.close()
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

    static func read(from socket: AdbSocket, stream: ServerLink.Stream, startup: AdbOperation? = nil) throws -> StreamPacket {
        let header = [UInt8](try socket.read(12, operation: startup))
        let first = header[0..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let last = header[8..<12].reduce(0) { $0 << 8 | Int($1) }
        if first >> 63 == 1 {
            let width = Int(first & 0xffff_ffff)
            guard stream == .video, (1...16384).contains(width), (1...16384).contains(last) else {
                throw AdbError(message: "The phone sent an invalid video size.")
            }
            return .size(width: width, height: last)
        }
        let config = first >> 62 & 1 == 1
        // Allow large H.264 keyframes. Configuration and raw stereo PCM are
        // much smaller. Check the header before allocating the payload.
        let limit = stream == .video && !config ? 16 * 1024 * 1024 : 1024 * 1024
        guard (1...limit).contains(last), stream != .audio || (!config && last.isMultiple(of: 4)) else {
            throw AdbError(message: "The phone sent an invalid media packet.")
        }
        let payload = try socket.read(last, operation: startup ?? AdbOperation())
        if config { return .config(payload) }
        return .media(payload, pts: Int64(first & ((1 << 61) - 1)), isKey: first >> 61 & 1 == 1)
    }
}
