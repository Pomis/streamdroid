import Foundation

struct AdbError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The adb command line tool, for the jobs it already does well.
enum Adb {
    /// Also finds platform-tools installed while the app was open.
    static var binary: URL? {
        let environment = ProcessInfo.processInfo.environment
        var paths = ["ANDROID_HOME", "ANDROID_SDK_ROOT"]
            .compactMap { environment[$0] }
            .map { $0 + "/platform-tools/adb" }
        paths += [
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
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

    @discardableResult
    static func run(_ arguments: [String]) throws -> Data {
        try run(process(arguments), operation: AdbOperation(timeout: 15))
    }

    /// Bulk transfers and APK installs can legitimately take many minutes.
    @discardableResult
    static func transfer(_ arguments: [String]) throws -> Data {
        try run(process(arguments), operation: AdbOperation(timeout: 3600))
    }

    /// Drain both pipes together. A command may fill stderr, close stdout
    /// early or leave a pipe open in a child. None may outlive the deadline.
    static func run(_ process: Process, operation: AdbOperation) throws -> Data {
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try operation.check()
        try process.run()
        var pipes = [output, errors].map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var data = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 65536)
        do {
            while pipes.contains(where: { $0.fd >= 0 }) {
                try operation.wait(&pipes)
                for i in pipes.indices where pipes[i].revents != 0 {
                    let count = read(pipes[i].fd, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else { throw POSIXError(.EIO) }
                    if count == 0 { pipes[i].fd = -1; continue }
                    guard data[i].count + count <= (i == 0 ? 128 : 4) * 1024 * 1024 else {
                        throw AdbError(message: "The adb response is too large.")
                    }
                    data[i].append(contentsOf: buffer[..<count])
                }
            }
            while exited.wait(timeout: .now() + 0.05) == .timedOut { try operation.check() }
        } catch {
            // Only our command-line client, never the shared adb daemon.
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            throw error
        }
        guard process.terminationStatus == 0 else {
            let text = String(decoding: (data[1].isEmpty ? data[0] : data[1]).suffix(4096), as: UTF8.self)
            throw AdbError(message: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data[0]
    }

    static func shell(_ serial: String, _ command: String) throws -> String {
        String(decoding: try run(["-s", serial, "shell", command]), as: UTF8.self)
    }
}
