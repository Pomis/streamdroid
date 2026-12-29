import Foundation

/// Runs against temporary files, local child processes and a loopback socket.
/// Never contacts the user's adb server or a phone.
@main
struct Reliability {
    static func main() async throws {
        try await files()
        try processes()
        try packets()
        try await typing()
        print("File publication, adb deadlines, protocol checks and typing passed")
    }

    private static func expectFailure<T>(_ work: () throws -> T) {
        do {
            _ = try work()
            fatalError("Operation unexpectedly succeeded")
        } catch {}
    }

    private static func files() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }

        let file = PhoneFile(path: "/sdcard/Download/Trip.png", date: Date(), size: 1)
        let url = folder.appendingPathComponent(file.name)
        try Data([0]).write(to: url)
        expectFailure {
            try PhoneFiles.copy(file, from: "test", to: url, onCollision: .number) { args in
                precondition(args[2] == "pull" && args.last != url.path)
                try Data([1]).write(to: URL(fileURLWithPath: args.last!))
                throw AdbError(message: "Unplugged")
            }
        }
        expectFailure {
            try PhoneFiles.copy(file, from: "test", to: url, onCollision: .fail) { args in
                try Data([2]).write(to: URL(fileURLWithPath: args.last!))
                return Data()
            }
        }
        let original = try Data(contentsOf: url)
        let names = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(original == Data([0]) && names == [file.name])

        // Race screenshots and pulls with an identical destination.
        try await withThrowingTaskGroup(of: URL.self) { group in
            for i in 1...16 {
                group.addTask {
                    let bytes = Data([UInt8(i)])
                    if i.isMultiple(of: 2) { return try StagedFile.save(bytes, to: url) }
                    return try PhoneFiles.copy(file, from: "test", to: url, onCollision: .number) { args in
                        try bytes.write(to: URL(fileURLWithPath: args.last!))
                        return Data()
                    }
                }
            }
            var saved = Set<URL>()
            for try await destination in group { saved.insert(destination) }
            precondition(saved.count == 16 && !saved.contains(url))
        }
        let all = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let contents = try all.map { try Data(contentsOf: $0) }
        precondition(all.count == 17 && Set(contents) == Set((0...16).map { Data([UInt8($0)]) }))

        // Folder pulls also need exclusive publication and recursive cleanup.
        let directory = folder.appendingPathComponent("Trip")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let staged = try StagedFile(for: directory)
        try fm.createDirectory(at: staged.url, withIntermediateDirectories: false)
        let saved = try staged.publish()
        precondition(saved.lastPathComponent == "Trip 2" && fm.fileExists(atPath: directory.path))
    }

    private static func processes() throws {
        func shell(_ command: String) -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            return process
        }
        let noisy = shell("head -c 262144 /dev/zero >&2; printf done")
        let data = try Adb.run(noisy, operation: AdbOperation(timeout: 3))
        precondition(data == Data("done".utf8))
        for command in ["exec sleep 5", "exec 1>&- 2>&-; exec sleep 5", "trap '' TERM; exec sleep 5"] {
            let process = shell(command)
            let start = ContinuousClock.now
            expectFailure { try Adb.run(process, operation: AdbOperation(timeout: 0.15)) }
            process.waitUntilExit()
            precondition(start.duration(to: .now) < .seconds(2))
        }
    }

    /// The kernel chooses an unused port. Each test owns both ends.
    private static func connected(_ body: (AdbSocket, Int32) throws -> Void) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        precondition(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout.size(ofValue: address))
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(listener, $0, length) == 0)
                precondition(getsockname(listener, $0, &length) == 0)
            }
        }
        precondition(listen(listener, 1) == 0)
        let client = try AdbSocket(port: UInt16(bigEndian: address.sin_port))
        let peer = accept(listener, nil, nil)
        precondition(peer >= 0)
        defer { close(peer) }
        try body(client, peer)
    }

    private static func packets() throws {
        try connected { socket, peer in
            func send(_ bytes: [UInt8]) {
                precondition(write(peer, bytes, bytes.count) == bytes.count)
            }
            send([0x80,0,0,1, 0,0,4,56, 0,0,7,128])
            guard case .size(1080, 1920) = try StreamPacket.read(from: socket, stream: .video) else { fatalError() }
            send([0x20,0,0,0,0,0,0,42, 0,0,0,2, 1,2])
            guard case let .media(bytes, 42, true) = try StreamPacket.read(from: socket, stream: .video),
                  bytes == Data([1,2]) else { fatalError() }
            send([1, 0,0,0,0,0,0,0,0, 0, 0,0,0,2, 0xc3,0xa9])
            let ack = try ControlChannel.readClipboard(from: socket)
            let text = try ControlChannel.readClipboard(from: socket)
            precondition(ack == nil && text == "é")
            // No payload follows these bad headers. Reject them immediately.
            let start = ContinuousClock.now
            send([0x80,0,0,0, 0,0,0,0, 0,0,7,128])
            expectFailure { try StreamPacket.read(from: socket, stream: .video) }
            send([0,0,0,0,0,0,0,0, 0xff,0xff,0xff,0xff])
            expectFailure { try StreamPacket.read(from: socket, stream: .video) }
            send([0x40,0,0,0,0,0,0,0, 0,0x10,0,1])
            expectFailure { try StreamPacket.read(from: socket, stream: .video) }
            send([0,0,0,0,0,0,0,0, 0,0,0,3])
            expectFailure { try StreamPacket.read(from: socket, stream: .audio) }
            send([0, 0,4,0,0])
            expectFailure { try ControlChannel.readClipboard(from: socket) }
            precondition(start.duration(to: .now) < .seconds(1))
            send([0,0,0])
            shutdown(peer, SHUT_WR)
            expectFailure { try StreamPacket.read(from: socket, stream: .video) }
        }
        try connected { socket, peer in
            precondition(write(peer, [UInt8(0)], 1) == 1)
            let start = ContinuousClock.now
            expectFailure { try socket.read(12, operation: AdbOperation(timeout: 0.15)) }
            let startup = AdbOperation(timeout: 5)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { startup.cancel() }
            do {
                try socket.request("host:version", operation: startup)
                fatalError("Cancelled request completed")
            } catch is CancellationError {}
            precondition(start.duration(to: .now) < .seconds(1))
        }
        try connected { socket, _ in
            let start = ContinuousClock.now
            let packet = Data(count: 8 * 1024 * 1024)
            expectFailure { try socket.write(packet, operation: AdbOperation(timeout: 0.15)) }
            precondition(start.duration(to: .now) < .seconds(1))
        }
        try connected { socket, _ in
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                expectFailure { try socket.read(1) }
                done.signal()
            }
            usleep(50_000)
            socket.close()
            precondition(done.wait(timeout: .now() + 1) == .success)
        }
    }

    @MainActor private static func typing() async throws {
        let paste = try ControlMessage.setClipboard("é", paste: true).encode()
        precondition(paste == Data([9, 0,0,0,0,0,0,0,0, 1, 0,0,0,2, 0xc3,0xa9]))
        expectFailure { try ControlMessage.setClipboard(String(repeating: "é", count: 131072), paste: true).encode() }
        var messages: [Data] = []
        let queue = TypingQueue { messages.append(try! $0.encode()) }
        queue.type("é")
        queue.press(.rotate)
        try await Task.sleep(for: .milliseconds(650))
        precondition(messages == [paste, Data([11])])
        queue.type("é")
        queue.clear()
        try await Task.sleep(for: .milliseconds(200))
        precondition(messages.count == 2)
    }
}
