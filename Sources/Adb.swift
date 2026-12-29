import Foundation

struct AdbError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A connection to the adb server that is already running on this Mac.
/// Talking to it directly avoids one process per call and leaves no port
/// forwards behind.
final class AdbSocket: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AdbError(message: "Could not open a socket.") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(5037).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(fd)
            throw AdbError(message: "The adb server is not running.")
        }
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        self.fd = fd
    }

    /// Opens a service on one phone, such as `localabstract:name`.
    convenience init(serial: String, service: String) throws {
        try self.init()
        do {
            try request("host:transport:\(serial)")
            try request(service)
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
        Darwin.close(fd)
    }

    /// Wakes any blocked read. The descriptor itself is released in deinit, so
    /// its number cannot be reused under a thread that still reads from it.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }

    func request(_ service: String) throws {
        let body = Data(service.utf8)
        try write(Data(String(format: "%04x", body.count).utf8) + body)
        let status = String(decoding: try read(4), as: UTF8.self)
        guard status == "OKAY" else {
            let reason = (try? readBlock()) ?? "refused"
            throw AdbError(message: reason)
        }
    }

    /// A string prefixed by its length as four hex digits.
    func readBlock() throws -> String {
        let header = String(decoding: try read(4), as: UTF8.self)
        guard let length = Int(header, radix: 16) else {
            throw AdbError(message: "Unexpected reply from adb.")
        }
        return String(decoding: try read(length), as: UTF8.self)
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw AdbError(message: "The connection closed.") }
                offset += sent
            }
        }
    }

    /// A preview helper that stops answering must not tie up the grid.
    func setReadTimeout(seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    func readToEnd(limit: Int) -> Data? {
        var data = Data(), piece = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = min(piece.count, limit + 1 - data.count)
            let received = recv(fd, &piece, count, 0)
            if received < 0 && errno == EINTR { continue }
            if received == 0 { return data }
            guard received > 0, data.count + received <= limit else { return nil }
            data.append(contentsOf: piece[0..<received])
        }
    }

    func read(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            var offset = 0
            while offset < count {
                let received = recv(fd, raw.baseAddress! + offset, count - offset, 0)
                if received < 0 && errno == EINTR { continue }
                guard received > 0 else { throw AdbError(message: "The connection closed.") }
                offset += received
            }
        }
        return data
    }
}

/// The adb command line tool, for the jobs it already does well.
enum Adb {
    private static let lock = NSLock()
    private static var cachedBinary: URL?

    /// Finds adb, caching only once present so installing platform-tools while
    /// the app is already open works without a relaunch.
    static var binary: URL? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedBinary, FileManager.default.isExecutableFile(atPath: cached.path) {
            return cached
        }
        let environment = ProcessInfo.processInfo.environment
        var paths = ["ANDROID_HOME", "ANDROID_SDK_ROOT"]
            .compactMap { environment[$0] }
            .map { $0 + "/platform-tools/adb" }
        paths += [
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        let found = paths.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
        cachedBinary = found
        return found
    }

    static func process(_ arguments: [String]) throws -> Process {
        guard let binary else {
            throw AdbError(message: "adb was not found. Install Android platform-tools (brew install --cask android-platform-tools).")
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        return process
    }

    /// Runs adb and returns its output. Blocks, so call it off the main thread.
    @discardableResult
    static func run(_ arguments: [String]) throws -> Data {
        let process = try process(arguments)
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        // Read stderr on another thread, or a chatty command could fill its pipe
        // and never finish.
        var errorData = Data()
        let group = DispatchGroup()
        try process.run()
        DispatchQueue.global().async(group: group) {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errorData + data, as: UTF8.self)
            throw AdbError(message: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    static func shell(_ serial: String, _ command: String) throws -> String {
        String(decoding: try run(["-s", serial, "shell", command]), as: UTF8.self)
    }
}
