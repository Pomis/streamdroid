import Foundation

/// Write in a private directory on the destination volume. Only a completed
/// file (or directory) is ever visible under the requested name.
final class StagedFile {
    enum Collision { case fail, number }

    let url: URL
    private let directory: URL
    private let destination: URL

    init(for destination: URL) throws {
        self.destination = destination
        directory = destination.deletingLastPathComponent()
            .appendingPathComponent(".streamdroid-\(UUID().uuidString)", isDirectory: true)
        url = directory.appendingPathComponent(destination.lastPathComponent, isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// The kernel checks and claims the name in one step, even when two
    /// windows finish together or a different app creates the file first.
    func publish(onCollision policy: Collision = .number) throws -> URL {
        var candidate = destination
        var number = 1
        while renamex_np(url.path, candidate.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EEXIST, policy == .number else {
                if code == EEXIST {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: candidate.path])
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            number += 1
            let stem = destination.deletingPathExtension().lastPathComponent
            let ext = destination.pathExtension
            let name = "\(stem) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            candidate = destination.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
        }
        return candidate
    }

    static func save(_ data: Data, to destination: URL) throws -> URL {
        let file = try StagedFile(for: destination)
        try data.write(to: file.url)
        return try file.publish()
    }
}
