import Foundation
import Observation

struct Device: Identifiable, Equatable {
    enum State: Equatable { case ready, unauthorized, offline }

    let serial: String
    var state: State
    var name: String
    var android: String?
    var battery: Int?

    var id: String { serial }
    /// Phones on Wi-Fi are listed by address, or by their mDNS name.
    var isWireless: Bool { serial.contains(":") || serial.contains("._adb") }

    private var version: Int { android.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0 }
    var sharesSound: Bool { version >= 11 }
    /// Whether the phone can play its sound and share it at the same time.
    var playsWhileSharing: Bool { version >= 13 }

    var detail: String {
        switch state {
        case .unauthorized: "Allow USB debugging on the phone"
        case .offline: "Not responding"
        case .ready:
            [android.map { "Android \($0)" }, isWireless ? "Wi-Fi" : "USB", battery.map { "\($0)%" }]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// The phones adb can see, updated as they come and go.
@MainActor @Observable
final class DeviceStore {
    static let shared = DeviceStore()

    private(set) var devices: [Device] = []
    private(set) var problem: String?
    @ObservationIgnored var onChange: ([Device]) -> Void = { _ in }
    @ObservationIgnored private var started = false

    func start() {
        guard !started else { return }
        started = true
        Thread { [weak self] in
            while true {
                do {
                    let socket = try AdbSocket()
                    try socket.request("host:track-devices-l")
                    while true {
                        let list = try socket.readBlock()
                        DispatchQueue.main.async { self?.update(list) }
                    }
                } catch {
                    // Never restarts a running server: other tools share it.
                    var problem: String?
                    do { try Adb.run(["start-server"]) } catch { problem = error.localizedDescription }
                    DispatchQueue.main.async { self?.problem = problem }
                    Thread.sleep(forTimeInterval: problem == nil ? 1 : 3)
                }
            }
        }.start()
    }

    private func update(_ list: String) {
        problem = nil
        let old = Dictionary(uniqueKeysWithValues: devices.map { ($0.serial, $0) })
        devices = list.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 2 else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }?.dropFirst(6)
                .replacingOccurrences(of: "_", with: " ")
            let state: Device.State = switch fields[1] {
            case "device": .ready
            case "unauthorized", "authorizing": .unauthorized
            default: .offline
            }
            var device = old[fields[0]]
                ?? Device(serial: fields[0], state: state, name: model ?? fields[0])
            device.state = state
            return device
        }
        for device in devices where device.state == .ready && old[device.serial]?.state != .ready {
            readDetails(of: device.serial)
        }
        onChange(devices)
    }

    private func readDetails(of serial: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let command = "getprop ro.build.version.release; settings get global device_name;"
                + " dumpsys battery | grep -m1 level"
            guard let text = try? Adb.shell(serial, command) else { return }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            DispatchQueue.main.async {
                guard let self, lines.count >= 3,
                      let index = self.devices.firstIndex(where: { $0.serial == serial }) else { return }
                self.devices[index].android = lines[0]
                if !lines[1].isEmpty, lines[1] != "null" { self.devices[index].name = lines[1] }
                self.devices[index].battery = Int(lines[2].filter(\.isNumber))
                self.onChange(self.devices)
            }
        }
    }
}

/// Phones that open by themselves when they are plugged in.
enum AutoOpen {
    private static let key = "autoOpen"
    static func contains(_ serial: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(serial) ?? false
    }
    static func toggle(_ serial: String) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        if let index = list.firstIndex(of: serial) { list.remove(at: index) } else { list.append(serial) }
        UserDefaults.standard.set(list, forKey: key)
    }
}

/// Whether a recording has the phone's sound. On unless switched off.
enum RecordedSound {
    private static let key = "recordsSilently"
    static var isOn: Bool { !UserDefaults.standard.bool(forKey: key) }
    static func toggle() { UserDefaults.standard.set(isOn, forKey: key) }
}
