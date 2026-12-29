import CoreGraphics
import Foundation

enum KeyAction: UInt8 { case down = 0, up = 1 }
enum TouchAction: UInt8 { case down = 0, up = 1, move = 2 }

/// Two fingers are enough for every gesture the Mac can make.
enum Finger: Int64 { case first = -2, second = -3 }

/// What the Mac sends to the phone.
enum ControlMessage {
    case key(KeyAction, code: Int32, repeats: Int32 = 0, meta: Int32 = 0)
    case text(String)
    case touch(TouchAction, finger: Finger, at: CGPoint, in: CGSize)
    case scroll(at: CGPoint, in: CGSize, x: Double, y: Double)
    case backOrWake(KeyAction)
    case notifications
    case copy(cut: Bool)
    case setClipboard(String, paste: Bool)
    case displayPower(Bool)
    case rotate
    case resetVideo
    case scanFile(String)

    // scrcpy 5.2 includes the type and length fields in its 256 KiB limit.
    static let maxSize = 1 << 18

    func encode() throws -> Data {
        var out = Data()
        switch self {
        case let .key(action, code, repeats, meta):
            out.append(contentsOf: [0, action.rawValue])
            out.put(code); out.put(repeats); out.put(meta)
        case let .text(text):
            out.append(1)
            try out.put(string: text)
        case let .touch(action, finger, point, size):
            out.append(contentsOf: [2, action.rawValue])
            out.put(finger.rawValue)
            out.put(point, in: size)
            out.put(UInt16(action == .up ? 0 : 0xffff))
            out.put(Int32(0)); out.put(Int32(0))
        case let .scroll(point, size, x, y):
            out.append(3)
            out.put(point, in: size)
            for value in [x, y] {
                out.put(Int16(max(-1, min(1, value / 16)) * 32767))
            }
            out.put(Int32(0))
        case let .backOrWake(action):
            out.append(contentsOf: [4, action.rawValue])
        case .notifications:
            out.append(5)
        case let .copy(cut):
            out.append(contentsOf: [8, cut ? 2 : 1])
        case let .setClipboard(text, paste):
            out.append(9)
            out.put(Int64(0))
            out.append(paste ? 1 : 0)
            try out.put(string: text)
        case let .displayPower(on):
            out.append(contentsOf: [10, on ? 1 : 0])
        case .rotate:
            out.append(11)
        case .resetVideo:
            out.append(17)
        case let .scanFile(path):
            out.append(22)
            try out.put(string: path)
        }
        return out
    }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func put(string: String) throws {
        guard string.utf8.count <= ControlMessage.maxSize - count - 4 else {
            throw AdbError(message: "The text is too long to send to the phone in one message.")
        }
        let bytes = Data(string.utf8)
        put(UInt32(bytes.count))
        append(bytes)
    }

    mutating func put(_ point: CGPoint, in size: CGSize) {
        put(Int32(point.x)); put(Int32(point.y))
        put(UInt16(size.width)); put(UInt16(size.height))
    }
}
