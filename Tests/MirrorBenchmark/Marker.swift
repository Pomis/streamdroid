import CoreImage

// MarkerActivity draws a 16-bit word and its inverse. Check both the fixed
// signature and the contrast of each pair before trusting the sequence.
func marker(in source: CIImage, context: CIContext) -> UInt8? {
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
