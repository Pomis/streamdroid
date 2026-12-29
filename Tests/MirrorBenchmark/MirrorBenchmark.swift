import AppKit
import CoreImage
import QuartzCore

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

// MarkerActivity draws a 16-bit word and its inverse. Check both the fixed
// signature and the contrast of each pair before trusting the sequence.
private func marker(in source: CIImage, context: CIContext) -> UInt8? {
    // Core Image handles the hardware decoder’s compressed pixel formats.
    // Render the strip at 5 pixels per cell so edges never blend at the centre.
    let grid = source.samplingNearest().transformed(by: CGAffineTransform(
        a: 100 / source.extent.width, b: 0, c: 0, d: 125 / source.extent.height, tx: -10, ty: -57.5))
    var cells = [UInt8](repeating: 0, count: 800)
    cells.withUnsafeMutableBytes { bytes in
        context.render(grid, toBitmap: bytes.baseAddress!, rowBytes: 80,
                       bounds: CGRect(x: 0, y: 0, width: 80, height: 10),
                       format: .R8, colorSpace: nil)
    }
    var word = 0
    for bit in 0..<16 {
        let x = bit * 5 + 2
        let difference = Int(cells[2 * 80 + x]) - Int(cells[7 * 80 + x])
        guard abs(difference) > 128 else { return nil }
        if difference > 0 { word |= 1 << bit }
    }
    return word >> 8 == 0xd3 ? UInt8(word & 255) : nil
}

// Exercise the actual Core Image sampling path in CI without a phone.
private func checkMarker() throws {
    let context = CIContext()
    let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1000, height: 2000))
    func pattern(_ word: Int, swapRows: Bool = false) -> CIImage {
        var result = black
        for bit in 0..<16 {
            let on = word & (1 << bit) != 0
            let y = on != swapRows ? 1000 : 920
            let rect = CGRect(x: 100 + bit * 50, y: y, width: 50, height: 80)
            result = CIImage(color: .white).cropped(to: rect).composited(over: result)
        }
        return result
    }
    guard marker(in: pattern(0xd300), context: context) == 0,
          marker(in: pattern(0xd35a), context: context) == 90,
          marker(in: pattern(0xd3ff), context: context) == 255,
          marker(in: pattern(0x835a), context: context) == nil,
          marker(in: pattern(0xd35a, swapRows: true), context: context) == nil,
          marker(in: black, context: context) == nil else {
        throw Failure("Could not distinguish valid and invalid marker frames")
    }
    print("Marker checks passed")
}

@main @MainActor
private final class MirrorBenchmark {
    private let session: PhoneSession
    private let window: NSWindow
    private let screen: ScreenView
    private var sequence: UInt8?
    private var changes: [Double] = []
    private var lostMarker = false

    init(serial: String) {
        session = PhoneSession(device: Device(serial: serial, state: .ready, name: "Test phone"))
        screen = ScreenView(session: session)
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = screen
        let context = CIContext(options: [.cacheIntermediates: false])
        session.onFrame = { [weak self, render = session.onFrame] image in
            // Timestamp at decoded frame delivery, before rendering or reading pixels.
            let now = CACurrentMediaTime()
            render(image)
            let value = marker(in: CIImage(cvPixelBuffer: image), context: context)
            DispatchQueue.main.async {
                guard let self else { return }
                if value == nil && self.sequence != nil { self.lostMarker = true }
                if value != nil && value != self.sequence { self.changes.append(now) }
                self.sequence = value
            }
        }
    }

    private func checkTarget() throws -> UInt8 {
        guard session.state == .live, !lostMarker, let sequence else {
            throw Failure("Expected the StreamDroid benchmark pattern. Open it in the foreground on the test phone.")
        }
        return sequence
    }

    private func mouse(_ type: NSEvent.EventType, x: Double, y: Double) -> NSEvent {
        let point = screen.convert(CGPoint(x: x * screen.bounds.width, y: y * screen.bounds.height), to: nil)
        return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                  clickCount: 1, pressure: 1)!
    }

    private func click() async throws -> Double {
        let previous = try checkTarget()
        let event = mouse(.leftMouseDown, x: 0.25, y: 0.65)
        let start = CACurrentMediaTime()
        screen.mouseDown(with: event)
        defer { screen.liftFingers() }
        while CACurrentMediaTime() - start < 1 {
            try await Task.sleep(for: .milliseconds(2))
            let current = try checkTarget()
            if current == previous { continue }
            guard current == previous &+ 1, let end = changes.last, end >= start else {
                throw Failure("Unexpected marker during click")
            }
            return 1000 * (end - start)
        }
        throw Failure("No matching frame within one second")
    }

    private func drag() async throws -> Int {
        _ = try checkTarget()
        screen.mouseDown(with: mouse(.leftMouseDown, x: 0.7, y: 0.6))
        defer { screen.liftFingers() }
        let start = CACurrentMediaTime()
        // Schedule against one clock rather than accumulating sleeps. Allow
        // a second to settle, then count distinct changes in exactly 4 seconds.
        for step in 1...600 {
            let time = Double(step) / 120
            let wait = start + time - CACurrentMediaTime()
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            _ = try checkTarget()
            let y = 0.6 + 0.22 * sin(2 * .pi * time)
            screen.mouseDragged(with: mouse(.leftMouseDragged, x: 0.7, y: y))
        }
        try await Task.sleep(for: .milliseconds(100))
        _ = try checkTarget()
        let count = changes.filter { $0 >= start + 1 && $0 < start + 5 }.count
        guard count > 0 else { throw Failure("No movement detected during drag") }
        return count
    }

    private func run() async throws {
        session.connect()
        defer { session.close() }
        let deadline = CACurrentMediaTime() + 15
        while session.state == .connecting && CACurrentMediaTime() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard session.state == .live else { throw Failure("Connection failed: \(session.state)") }
        window.setContentSize(session.videoSize)
        try await Task.sleep(for: .seconds(1))
        _ = try checkTarget()
        print("Video \(Int(session.videoSize.width)) × \(Int(session.videoSize.height)), scrcpy \(ServerLink.version)")
        var times: [Double] = []
        for trial in 0..<33 {
            try await Task.sleep(for: .milliseconds(600))
            let ms = try await click()
            if trial >= 3 { times.append(ms) }
        }
        let sorted = times.sorted()
        print("Click to decoded change (ms):", times.map { String(format: "%.2f", $0) }.joined(separator: ", "))
        print(String(format: "Median %.2f ms, nearest-rank p95 %.2f ms", (sorted[14] + sorted[15]) / 2, sorted[28]))
        var counts: [Int] = []
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(600))
            counts.append(try await drag())
        }
        print("Changed frames per 4 s:", counts)
        print("Median \(Double(counts.sorted()[2]) / 4) fps")
    }

    static func main() async {
        do {
            guard CommandLine.arguments.count == 2 else { throw Failure("Expected a serial or --check") }
            let argument = CommandLine.arguments[1]
            if argument == "--check" { return try checkMarker() }
            _ = NSApplication.shared
            try await MirrorBenchmark(serial: argument).run()
        } catch {
            print("Benchmark stopped: \(error)")
            exit(1)
        }
    }
}
