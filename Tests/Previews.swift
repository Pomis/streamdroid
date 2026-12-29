import AppKit

@main
struct PreviewTest {
    static func main() async throws {
        let args = CommandLine.arguments
        try await checkConnection(args[1])
        let previews = FilePreviews(serial: args[1])
        let large = PhoneFile(path: args[2], date: Date(), size: Int64(args[3])!, galleryID: "999999999")
        let small = PhoneFile(path: args[4], date: Date(), size: 1024)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: destination) }
        let url = destination.appendingPathComponent(small.name)
        let saved = try PhoneFiles.copy(small, from: args[1], to: url, onCollision: .fail)
        let duplicate = try PhoneFiles.copy(small, from: args[1], to: url, onCollision: .number)
        precondition(saved != duplicate && FileManager.default.contentsEqual(atPath: saved.path, andPath: duplicate.path))
        guard let data = previews.scaledImage(large) else { fatalError("Missing large preview") }
        print("Original \(large.size) bytes, scaled preview \(data.count) bytes")
        precondition(data.count <= 512 * 1024)
        let missing = PhoneFile(path: large.path + ".missing", date: Date(), size: 1024)
        precondition(previews.picture(of: missing) == nil)
        let download = PhoneFile(path: args[5], date: Date(), size: Int64(args[6])!)
        var gallery = download
        gallery.galleryID = "999999998" // No existing thumbnail.
        gallery.galleryIsVideo = true
        let missingMovie = PhoneFile(path: download.path + ".missing.mp4", date: Date(), size: 1024)
        precondition(previews.picture(of: missingMovie) == nil)
        for file in [gallery, download] {
            // Neither tab should rely on the other tab's cached picture.
            let source = FilePreviews(serial: args[1])
            precondition(file.canPreview && file.isVideo)
            guard let image = source.picture(of: file) else { fatalError("Missing video preview") }
            precondition(image.size.height <= 400 && image.size.height > image.size.width)
            precondition(source.cachedPicture(of: file) === image)
        }
        guard let frame = previews.scaledImage(download) else { fatalError("Missing video frame") }
        precondition(frame.count < download.size && frame.count <= 512 * 1024)
        print("Video \(download.size) bytes, frame \(frame.count) bytes")
        for file in [small, large] {
            let image = previews.picture(of: file)!
            precondition(image.size.width <= 400 && image.size.height <= 400)
            precondition(previews.cachedPicture(of: file) === image)
            precondition(FilePreviews(serial: args[1]).cachedPicture(of: file) == nil)
        }
        print("Video, photo, missing and cached previews passed")
    }

    @MainActor private static func checkConnection(_ serial: String) async throws {
        let device = Device(serial: serial, state: .ready, name: "Emulator")
        let session = PhoneSession(device: device)
        defer { session.close() }
        session.connect()
        for _ in 0..<2 {
            let deadline = ContinuousClock.now + .seconds(15)
            while session.state == .connecting, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard session.state == .live else { fatalError("Connection failed: \(session.state)") }
            print("Decoded the first frame at \(session.videoSize)")
            session.deviceChanged(nil)
            precondition(session.state == .unplugged)
            session.deviceChanged(device)
        }
        // Also close while a fresh connection is still starting.
        precondition(session.state == .connecting)
    }
}
