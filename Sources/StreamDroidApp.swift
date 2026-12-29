import SwiftUI

@main
struct StreamDroidApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Phones", id: "phones") { PhonesView() }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 360, height: 320)
            .commands { PhoneCommands() }
        MenuBarExtra("StreamDroid", systemImage: "smartphone") { MenuBarView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var seen: Set<String> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        var requested = arguments.firstIndex(of: "--open")
            .flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        DeviceStore.shared.onChange = { [weak self] devices in
            guard let self else { return }
            PhoneWindows.shared.devicesChanged(devices)
            let ready = devices.filter { $0.state == .ready }
            for device in ready where !self.seen.contains(device.serial) {
                if device.serial == requested || AutoOpen.contains(device.serial) {
                    PhoneWindows.shared.open(device, quietly: true)
                    if device.serial == requested { requested = nil }
                }
            }
            self.seen = Set(ready.map(\.serial))
        }
        DeviceStore.shared.start()
        #if DEBUG
        TestDriver.startIfAsked()
        #endif
    }

    // It stays in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        DeviceStore.shared.onChange = { _ in }
        PhoneWindows.shared.closeAll()
        guard Recorder.isSaving else { return .terminateNow }
        Recorder.whenSaved { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct PhonesView: View {
    private let store = DeviceStore.shared

    var body: some View {
        Group {
            if store.devices.isEmpty {
                ContentUnavailableView(
                    "No Phone Connected", systemImage: "smartphone",
                    description: Text(store.problem ?? "Plug in an Android phone with USB debugging turned on."))
            } else {
                List(store.devices) { PhoneRow(device: $0) }
            }
        }
        .frame(minWidth: 300, minHeight: 220)
    }
}

private struct PhoneRow: View {
    let device: Device
    @State private var opensItself = false

    var body: some View {
        Button { PhoneWindows.shared.open(device) } label: {
            HStack(spacing: 12) {
                Image(systemName: "smartphone").font(.title2).foregroundStyle(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.headline)
                    Text(device.detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if device.state == .ready {
                    Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(device.state != .ready)
        .onAppear { opensItself = AutoOpen.contains(device.serial) }
        .contextMenu {
            Toggle("Open When Connected", isOn: Binding(get: { opensItself }, set: {
                AutoOpen.toggle(device.serial)
                opensItself = $0
            }))
        }
    }
}

private struct MenuBarView: View {
    private let store = DeviceStore.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if store.devices.isEmpty { Text("No Phone Connected") }
        ForEach(store.devices) { device in
            Button(device.name) { PhoneWindows.shared.open(device) }
                .disabled(device.state != .ready)
        }
        Divider()
        Button("Show All Phones") { NSApp.activate(); openWindow(id: "phones") }
        Button("Quit StreamDroid") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

/// The menu bar versions of what the phone window does, with shortcuts.
private struct PhoneCommands: Commands {
    private func on(_ action: @escaping (PhoneSession) -> Void) -> () -> Void {
        { if let session = PhoneWindows.shared.active { action(session) } }
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu("Phone") {
            Button("Screenshot", action: on { $0.takeScreenshot() }).keyboardShortcut("s")
            Button("Start or Stop Recording", action: on { $0.toggleRecording() }).keyboardShortcut("r")
            Button("Files on Phone") { PhoneWindows.shared.activeController?.showFiles() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Divider()
            Button("Back", action: on { $0.back() }).keyboardShortcut("[")
            Button("Home", action: on { $0.home() }).keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Recent Apps", action: on { $0.recents() }).keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Notifications", action: on { $0.send(.notifications) })
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button("Volume Up", action: on { $0.volume(up: true) }).keyboardShortcut(.upArrow)
            Button("Volume Down", action: on { $0.volume(up: false) }).keyboardShortcut(.downArrow)
            Button("Play or Mute Sound on This Mac", action: on { $0.toggleSound() })
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Divider()
            Button("Rotate", action: on { $0.send(.rotate) }).keyboardShortcut(.rightArrow)
            Button("Lock or Wake", action: on { $0.power() }).keyboardShortcut("l")
            Button("Turn Phone's Display Off or On", action: on { $0.toggleDisplay() })
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
        CommandGroup(before: .windowArrangement) {
            Button("Keep on Top") { PhoneWindows.shared.activeController?.toggleOnTop() }
                .keyboardShortcut("t", modifiers: [.command, .option])
        }
    }
}
