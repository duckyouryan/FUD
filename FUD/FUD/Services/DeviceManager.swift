import Combine
import Foundation

class DeviceManager: ObservableObject {
  static let shared = DeviceManager()

  @Published private(set) var knownDevices: [KnownDevice] = []
  private let saveURL: URL

  private init() {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first!
      .appendingPathComponent("FUD", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    saveURL = dir.appendingPathComponent("known_devices.json")
    load()
  }

  func device(byId id: String) -> KnownDevice? { knownDevices.first { $0.id == id } }

  func addOrUpdate(_ device: KnownDevice) {
    if let i = knownDevices.firstIndex(where: { $0.id == device.id }) {
      knownDevices[i] = device
    } else {
      knownDevices.append(device)
    }
    save()
  }

  func updateSettings(for id: String, settings: DeviceStreamSettings) {
    if let i = knownDevices.firstIndex(where: { $0.id == id }) {
      knownDevices[i].settings = settings
      save()
    }
  }

  func updateLastConnected(for id: String) {
    if let i = knownDevices.firstIndex(where: { $0.id == id }) {
      knownDevices[i].lastConnected = Date()
      save()
    }
  }

  func remove(_ device: KnownDevice) {
    let displays = ServerController.shared.displays
    Task { await displays.deleteDisplay(for: device) }
    knownDevices.removeAll { $0.id == device.id }
    save()
  }

  private func save() {
    do {
      let e = JSONEncoder()
      e.dateEncodingStrategy = .iso8601
      try e.encode(knownDevices).write(to: saveURL, options: .atomic)
    } catch { Log.info("[DeviceManager] Save: \(error)") }
  }

  private func load() {
    do {
      let d = JSONDecoder()
      d.dateDecodingStrategy = .iso8601
      knownDevices = try d.decode([KnownDevice].self, from: Data(contentsOf: saveURL))
    } catch { knownDevices = [] }
  }
}
