import AppKit

@main
struct PreviewTest {
    static func main() throws {
        let args = CommandLine.arguments
        let previews = FilePreviews(serial: args[1])
        let large = PhoneFile(path: args[2], date: Date(), size: Int64(args[3])!, galleryID: "999999999")
        let small = PhoneFile(path: args[4], date: Date(), size: 1024)
        guard let data = previews.scaledImage(large) else { fatalError("Missing large preview") }
        print("Original \(large.size) bytes, scaled preview \(data.count) bytes")
        precondition(data.count <= 512 * 1024)
        let missing = PhoneFile(path: large.path + ".missing", date: Date(), size: 1024)
        precondition(previews.picture(of: missing) == nil)
        for file in [small, large] {
            let image = previews.picture(of: file)!
            precondition(image.size.width <= 400 && image.size.height <= 400)
            precondition(previews.cachedPicture(of: file) === image)
            precondition(FilePreviews(serial: args[1]).cachedPicture(of: file) == nil)
        }
        print("Large, small, missing and cached previews passed")
    }
}
