import Foundation

/// Sends typed text to the phone in the right order.
///
/// The phone's virtual keyboard only maps plain ASCII reliably. Accented
/// letters, Cyrillic, and emoji go through the clipboard paste path, and
/// pastes sent too close together overwrite each other, so characters are
/// collected and pasted with a gap while later keys wait their turn.
@MainActor
final class TypingQueue {
    private enum Item { case text(String), message(ControlMessage) }

    private let send: (ControlMessage) -> Void
    private var items: [Item] = []
    private var isWaiting = false
    private var generation = 0

    private static let collect = 0.12
    private static let gap = 0.35

    init(send: @escaping (ControlMessage) -> Void) { self.send = send }

    func type(_ text: String) {
        if case let .text(earlier) = items.last {
            items[items.count - 1] = .text(earlier + text)
        } else {
            items.append(.text(text))
        }
        guard !isWaiting else { return }
        if Self.isAscii(text) { drain() } else { wait(Self.collect) }
    }

    func press(_ message: ControlMessage) {
        items.append(.message(message))
        if !isWaiting { drain() }
    }

    func clear() {
        generation += 1
        items = []
        isWaiting = false
    }

    private func drain() {
        while !items.isEmpty {
            switch items.removeFirst() {
            case let .message(message): send(message)
            case let .text(text) where Self.isAscii(text): send(.text(text))
            case let .text(text):
                send(.setClipboard(text, paste: true))
                return wait(Self.gap)
            }
        }
    }

    private func wait(_ seconds: Double) {
        isWaiting = true
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == token else { return }
            self.isWaiting = false
            self.drain()
        }
    }

    private static func isAscii(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { (0x20...0x7e).contains($0.value) }
    }
}
