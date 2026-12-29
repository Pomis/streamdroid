import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A file or folder on the phone.
struct PhoneFile: Hashable {
    let path: String
    let date: Date
    let size: Int64
    var isFolder = false
    /// The number Android's gallery knows it by.
    var galleryID: String?
    var galleryIsVideo: Bool?

    var name: String { (path as NSString).lastPathComponent }
    var type: UTType {
        if isFolder { return .folder }
        let type = UTType(filenameExtension: (path as NSString).pathExtension) ?? .data
        return type.conforms(to: .data) ? type : .data
    }
    var isVideo: Bool { galleryIsVideo ?? type.conforms(to: .movie) }
    var canPreview: Bool { galleryID != nil || isVideo || type.conforms(to: .image) }
    var detail: String {
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return isFolder ? "\(name)\n\(when)" : "\(name)\n\(when), \(size.formatted(.byteCount(style: .file)))"
    }
}

/// Reads the phone's files over adb. Everything here blocks, so call it off
/// the main thread.
enum PhoneFiles {
    enum Place: Int, CaseIterable { case photos, downloads }

    static func list(_ place: Place, on serial: String) throws -> [PhoneFile] {
        switch place {
        case .photos: try photos(serial)
        case .downloads: try downloads(serial)
        }
    }

    /// Photos, screenshots and videos, newest first, from Android's own index.
    private static func photos(_ serial: String) throws -> [PhoneFile] {
        let text = try Adb.shell(serial, "content query --uri content://media/external/file"
            + " --projection _id:date_added:_size:media_type:_data --where 'media_type=1 OR media_type=3'"
            + " --sort 'date_added DESC' 2>&1 | head -n 600")
        // The path comes last, because it may contain anything.
        let row = /^Row: \d+ _id=(\d+), date_added=(\d+), _size=(\w+), media_type=([13]), _data=(\/.+)$/
        let files = text.split(whereSeparator: \.isNewline).compactMap { line -> PhoneFile? in
            guard let match = line.wholeMatch(of: row) else { return nil }
            return PhoneFile(
                path: String(match.5), date: Date(timeIntervalSince1970: Double(match.2) ?? 0),
                size: Int64(match.3) ?? 0, galleryID: String(match.1), galleryIsVideo: match.4 == "3")
        }
        if files.isEmpty, text.contains("Error while accessing") {
            throw AdbError(message: "The phone did not list its photos.")
        }
        return files
    }

    private static func downloads(_ serial: String) throws -> [PhoneFile] {
        let folder = "/sdcard/Download/"
        let text = try Adb.shell(
            serial, "cd \(folder) && find . -mindepth 1 -maxdepth 1 -exec stat -c '%Y|%s|%F|%n' {} +")
        return text.split(whereSeparator: \.isNewline).compactMap { line -> PhoneFile? in
            let fields = line.split(separator: "|", maxSplits: 3).map(String.init)
            guard fields.count == 4, let time = Double(fields[0]), fields[3].hasPrefix("./"),
                  !fields[3].hasPrefix("./.") else { return nil }
            return PhoneFile(
                path: folder + fields[3].dropFirst(2), date: Date(timeIntervalSince1970: time),
                size: Int64(fields[1]) ?? 0, isFolder: fields[2] == "directory")
        }.sorted { $0.date > $1.date }
    }

    static func copy(_ file: PhoneFile, from serial: String, to url: URL,
                     onCollision: StagedFile.Collision, run: ([String]) throws -> Data = Adb.transfer) throws -> URL {
        let staged = try StagedFile(for: url)
        _ = try run(["-s", serial, "pull", "-a", file.path, staged.url.path])
        return try staged.publish(onCollision: onCollision)
    }
}

/// One per Files window. A phone's cached images never appear on another phone.
final class FilePreviews: @unchecked Sendable {
    private let serial: String
    private let cache = NSCache<NSString, NSImage>()
    private let limit = 512 * 1024
    private let lock = NSLock()
    private var helper: AdbSocket?
    private var retryAfter = Date.distantPast

    init(serial: String) {
        self.serial = serial
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    private func key(_ file: PhoneFile) -> NSString {
        "\(file.date.timeIntervalSince1970) \(file.size) \(file.path)" as NSString
    }

    func cachedPicture(of file: PhoneFile) -> NSImage? { cache.object(forKey: key(file)) }

    func picture(of file: PhoneFile) -> NSImage? {
        if let picture = cachedPicture(of: file) { return picture }
        if let bytes = smallFile(file), let picture = decode(bytes, for: file) { return picture }
        guard file.canPreview, let bytes = scaledImage(file) else { return nil }
        return decode(bytes, for: file)
    }

    private func decode(_ data: Data, for file: PhoneFile) -> NSImage? {
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 400,
              ] as CFDictionary)
        else { return nil }
        let picture = NSImage(cgImage: image, size: .zero)
        cache.setObject(picture, forKey: key(file), cost: image.bytesPerRow * image.height)
        return picture
    }

    /// Prefer the gallery's preview. Bound both ends even if the file changed
    /// size since it was listed.
    private func smallFile(_ file: PhoneFile) -> Data? {
        var paths: [String] = []
        if let id = file.galleryID {
            paths = ["Pictures", "Movies", "DCIM"].map { "/sdcard/\($0)/.thumbnails/\(id).jpg" }
        }
        if !file.isVideo, file.type.conforms(to: .image), file.size > 0, file.size <= limit {
            paths.append(file.path)
        }
        guard !paths.isEmpty else { return nil }
        let command = paths.map {
            "head -c \(limit + 1) '\($0.replacingOccurrences(of: "'", with: "'\\''"))' 2>/dev/null"
        }.joined(separator: " || ")
        let operation = AdbOperation(timeout: 5)
        guard let socket = try? AdbSocket(serial: serial, service: "exec:" + command, operation: operation) else { return nil }
        return try? socket.readToEnd(limit: limit, operation: operation)
    }

    /// One reusable connection keeps large originals on the phone and limits
    /// the phone to one decode at a time. Dropping the socket ends the helper.
    func scaledImage(_ file: PhoneFile) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard Date() >= retryAfter, !file.path.isEmpty, file.path.utf8.count <= 4096 else { return nil }
        do {
            if helper == nil {
                guard let dex = Bundle.main.url(forResource: "preview", withExtension: "dex") else { return nil }
                let path = "/data/local/tmp/streamdroid-\(UUID().uuidString).dex"
                try Adb.run(["-s", serial, "push", dex.path, path])
                let command = "chmod 400 \(path) && CLASSPATH=\(path) app_process / dev.pomisoft.streamdroid.Preview \(path)"
                let socket = try AdbSocket(serial: serial, service: "exec:(\(command); rm -f \(path)) 2>/dev/null")
                helper = socket
            }
            guard let helper else { return nil }
            var length = UInt32(file.path.utf8.count).bigEndian
            var request = Data([file.isVideo ? 1 : 0])
            withUnsafeBytes(of: &length) { request.append(contentsOf: $0) }
            request.append(contentsOf: file.path.utf8)
            let operation = AdbOperation(timeout: 5)
            try helper.write(request, operation: operation)
            let size = try helper.read(4, operation: operation).reduce(0) { $0 << 8 | Int($1) }
            guard size <= limit else { throw AdbError(message: "Invalid preview size.") }
            return size == 0 ? nil : try helper.read(size, operation: operation)
        } catch {
            helper = nil
            retryAfter = Date().addingTimeInterval(5)
            return nil
        }
    }
}
