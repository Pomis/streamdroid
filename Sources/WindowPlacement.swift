import Foundation

/// The same phone may have two physical screens on a single logical display,
/// or a different logical ID for each panel. Rotation is part of the key.
struct WindowPlacement {
    let frame: CGRect
    let minimum: CGSize

    static func key(serial: String, displayID: Int, size: CGSize) -> String {
        "mirrorFrame.\(serial).\(displayID).\(Int(size.width))x\(Int(size.height))"
    }

    init(size: CGSize, visible: CGRect, chrome: CGFloat, previous: CGRect, saved: CGRect?, longSide: CGFloat) {
        let aspect = size.width / size.height
        let availableHeight = max(1, visible.height - chrome)
        let maxWidth = min(visible.width, availableHeight * aspect)
        // The toolbar may need to overflow on a small Mac with a very tall
        // cover display. Never enforce a minimum taller than the desktop.
        let minWidth = min(size.width > size.height ? 480 : 330, maxWidth)
        minimum = CGSize(width: minWidth, height: minWidth / aspect)

        let preferred = longSide > 0 ? longSide : visible.height * 0.85
        let width = min(maxWidth, max(minWidth, saved?.width ?? (preferred * min(1, aspect)).rounded()))
        // Preserve AppKit’s pixel rounding on a restored, user-sized window.
        let restored = saved.map { $0.height - chrome }
        let contentHeight = restored.flatMap { abs($0 - width / aspect) < 2 ? $0 : nil } ?? (width / aspect).rounded()
        let height = min(availableHeight, max(minimum.height, contentHeight)) + chrome
        let centre = previous.width < 50 ? visible.midX : previous.midX
        let x = saved?.minX ?? (centre - width / 2)
        let y = saved?.minY ?? (previous.width < 50 ? visible.midY - height / 2 : previous.maxY - height)
        frame = CGRect(x: max(visible.minX, min(visible.maxX - width, x)),
                       y: max(visible.minY, min(visible.maxY - height, y)), width: width, height: height)
    }
}
