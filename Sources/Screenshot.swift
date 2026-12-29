import CoreImage
import ImageIO
import os

/// One reference to the most recent decoded frame, scoped to a single connection.
/// No pixel copies or image conversion while mirroring.
final class ScreenshotSource: Sendable {
    private let latest = OSAllocatedUnfairLock(uncheckedState: CVPixelBuffer?.none)
    var hasFrame: Bool { latest.withLockUnchecked { $0 != nil } }

    func update(_ frame: CVPixelBuffer?) {
        latest.withLockUnchecked { $0 = frame }
    }

    /// Keep the frame visible at the key press, before waiting for Android.
    func snapshot() -> Screenshot {
        let frame = latest.withLockUnchecked { $0 }
        return Screenshot(fallback: frame.map { CIImage(cvPixelBuffer: $0) })
    }
}

struct Screenshot: Sendable {
    let fallback: CIImage?
    private static let context = CIContext(options: [.cacheIntermediates: false])

    struct Picture {
        let png: Data
        let fromMirror: Bool
    }

    func capture(serial: String, useDefaultDisplay: Bool = true, run: ([String]) throws -> Data = Adb.run) throws -> Picture {
        // A non-PTY shell keeps Android's stderr separate from binary stdout.
        if useDefaultDisplay, let reply = try? run(["-s", serial, "shell", "-T", "screencap", "-p"]),
           let png = Self.phonePNG(reply) {
            return Picture(png: png, fromMirror: false)
        }
        guard let fallback, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let png = Self.context.pngRepresentation(of: fallback, format: .RGBA8, colorSpace: space)
        else { throw AdbError(message: "No picture available. Wait for the phone screen and try again.") }
        return Picture(png: png, fromMirror: true)
    }

    /// Older phones may still mix diagnostics into the stream. Keep the
    /// original PNG bytes, and reject partial captures before saving them.
    private static func phonePNG(_ reply: Data) -> Data? {
        let header = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let end = Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
        guard let start = reply.range(of: header),
              let finish = reply.range(of: end, options: .backwards),
              finish.lowerBound > start.upperBound else { return nil }
        let png = reply[start.lowerBound..<finish.upperBound]
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return png
    }
}
