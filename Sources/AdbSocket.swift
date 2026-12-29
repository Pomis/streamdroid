import Foundation
import os

/// One monotonic budget shared by every step of an operation. Retrying, or
/// receiving another byte of a partial reply, never renews the deadline.
final class AdbOperation: Sendable {
    private let deadline: DispatchTime
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    init(timeout: TimeInterval = 10) { deadline = .now() + timeout }

    func cancel() { cancelled.withLock { $0 = true } }
    var isCancelled: Bool { cancelled.withLock { $0 } }

    func check() throws {
        if isCancelled { throw CancellationError() }
        guard DispatchTime.now() < deadline else { throw AdbError(message: "The phone did not answer in time.") }
    }

    /// Check cancellation at least every 100 ms while blocked. Idle live
    /// streams use an indefinite poll instead and wake on socket shutdown.
    func wait(_ descriptors: inout [pollfd]) throws {
        while true {
            try check()
            let now = DispatchTime.now().uptimeNanoseconds
            let remaining = max(now, deadline.uptimeNanoseconds) - now
            let timeout = Int32(min(100, remaining / 1_000_000 + 1))
            let count = nfds_t(descriptors.count)
            let result = poll(&descriptors, count, timeout)
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw POSIXError(.EIO) }
        }
    }
}

/// A connection to the adb server on this Mac. Nonblocking I/O makes the
/// deadline apply to connect, service negotiation and partial reads alike.
final class AdbSocket: Sendable {
    private let fd: Int32
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(port: UInt16 = 5037, operation: AdbOperation = AdbOperation()) throws {
        try operation.check()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AdbError(message: "Could not open a socket.") }
        self.fd = fd
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let unavailable = AdbError(message: "The adb server is not running.")
            guard errno == EINPROGRESS else { throw unavailable }
            try wait(for: POLLOUT, operation: operation)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { throw unavailable }
        }
    }

    convenience init(serial: String, service: String, operation: AdbOperation = AdbOperation()) throws {
        try self.init(operation: operation)
        try request("host:transport:\(serial)", operation: operation)
        try request(service, operation: operation)
    }

    deinit {
        close()
        Darwin.close(fd)
    }

    /// Hold the descriptor until deinit so another socket cannot reuse its
    /// number underneath a reader that is still waking up.
    func close() {
        closed.withLock { closed in
            guard !closed else { return }
            closed = true
            shutdown(fd, SHUT_RDWR)
        }
    }

    private func wait(for events: Int32, operation: AdbOperation?) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        if let operation {
            var descriptors = [descriptor]
            try operation.wait(&descriptors)
        } else {
            while poll(&descriptor, 1, -1) < 0 {
                if errno != EINTR { throw POSIXError(.EIO) }
            }
        }
    }

    func request(_ service: String, operation: AdbOperation = AdbOperation()) throws {
        let body = Data(service.utf8)
        guard body.count <= 0xffff else { throw AdbError(message: "The adb request is too long.") }
        try write(Data(String(format: "%04x", body.count).utf8) + body, operation: operation)
        let status = String(decoding: try read(4, operation: operation), as: UTF8.self)
        guard status == "OKAY" else {
            let reason = (try? readBlock(operation: operation)) ?? "refused"
            throw AdbError(message: reason)
        }
    }

    func readBlock(operation: AdbOperation? = nil) throws -> String {
        let header = String(decoding: try read(4, operation: operation), as: UTF8.self)
        guard let length = UInt16(header, radix: 16) else {
            throw AdbError(message: "Unexpected reply from adb.")
        }
        return String(decoding: try read(Int(length), operation: operation ?? AdbOperation()), as: UTF8.self)
    }

    func write(_ data: Data, operation: AdbOperation = AdbOperation()) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try operation.check()
                let sent = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if sent < 0 && errno == EINTR { continue }
                if sent < 0 && errno == EAGAIN {
                    try wait(for: POLLOUT, operation: operation)
                    continue
                }
                guard sent > 0 else { throw AdbError(message: "The connection closed.") }
                offset += sent
            }
        }
    }

    private func receive(_ buffer: UnsafeMutableRawPointer, count: Int, operation: AdbOperation?) throws -> Int {
        while true {
            try operation?.check()
            let received = recv(fd, buffer, count, 0)
            if received >= 0 { return received }
            if errno == EINTR { continue }
            guard errno == EAGAIN else { throw AdbError(message: "The connection closed.") }
            try wait(for: POLLIN, operation: operation)
        }
    }

    func readToEnd(limit: Int, operation: AdbOperation) throws -> Data {
        var data = Data(), piece = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = min(piece.count, limit + 1 - data.count)
            let received = try receive(&piece, count: count, operation: operation)
            if received == 0 { return data }
            guard data.count + received <= limit else { throw AdbError(message: "The preview is too large.") }
            data.append(contentsOf: piece[..<received])
        }
    }

    /// An idle subscription may wait forever for its first byte, never for
    /// the rest of a message. Callers validate protocol-specific sizes first.
    func read(_ count: Int, operation: AdbOperation? = nil) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            var offset = 0, budget = operation
            while offset < count {
                let received = try receive(raw.baseAddress! + offset, count: count - offset, operation: budget)
                guard received > 0 else { throw AdbError(message: "The connection closed.") }
                offset += received
                if offset < count, budget == nil { budget = AdbOperation() }
            }
        }
        return data
    }
}
