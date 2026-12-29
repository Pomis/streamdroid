import Foundation
import ImageIO

enum Screenshots {
    static func check(_ source: ScreenshotSource) throws {
        let shot = source.snapshot()
        source.update(nil) // The stream resized before the phone answered.

        let fallback = try shot.capture(serial: "test") { _ in throw AdbError(message: "failed") }
        guard fallback.fromMirror,
              let image = CGImageSourceCreateWithData(fallback.png as CFData, nil),
              let frame = CGImageSourceCreateImageAtIndex(image, 0, nil)
        else { fatalError("Missing fallback PNG") }
        precondition(frame.width == 1080 && frame.height == 1920)

        let cover = try shot.capture(serial: "test", useDefaultDisplay: false) { _ in
            fatalError("Read the default panel while mirroring a different display")
        }
        precondition(cover.fromMirror && !cover.png.isEmpty)
        let png = fallback.png
        let warning = Data("Warning: multiple displays\n".utf8)
        for reply in [png, warning + png, png + warning, warning + png + warning] {
            let picture = try source.snapshot().capture(serial: "test") { args in
                precondition(args == ["-s", "test", "shell", "-T", "screencap", "-p"])
                return reply
            }
            precondition(!picture.fromMirror && picture.png == png)
        }
        let broken = png.prefix(8) + warning + png.suffix(12)
        for reply in [Data(), warning, Data(png.dropLast(10)), broken] {
            let picture = try shot.capture(serial: "test") { _ in reply }
            precondition(picture.fromMirror && !picture.png.isEmpty)
        }
        do {
            _ = try source.snapshot().capture(serial: "test") { _ in Data() }
            fatalError("Used a stale frame after the stream reset")
        } catch is AdbError {}
        print("Screenshots passed: original PNG, warnings, invalid data, failed command, frame reset")
    }
}
