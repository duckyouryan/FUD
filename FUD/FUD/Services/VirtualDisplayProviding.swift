import CoreGraphics
import Foundation

/// Who actually creates the virtual screens devices stream from.
///
/// Two implementations exist because they fail in completely different ways.
/// BetterDisplay is a separate application that has to be installed, running
/// and answering on localhost - when it isn't, half of `BetterDisplayService`
/// is there to notice and cope. The CoreGraphics path has no such moving
/// parts, but it talks to private API, so it can break on a major macOS
/// update instead. Keeping both means neither failure mode is fatal.
nonisolated enum DisplayProvider: String, CaseIterable, Identifiable, Codable {
  case cgVirtual
  case betterDisplay

  var id: String { rawValue }

  var label: String {
    switch self {
    case .cgVirtual: return String(localized: "Встроенный")
    case .betterDisplay: return "BetterDisplay"
    }
  }

  /// Shown under the picker - the trade-off in one line.
  var detail: String {
    switch self {
    case .cgVirtual: return String(localized: "Без сторонних программ, приватное API macOS")
    case .betterDisplay: return String(localized: "Нужен запущенный BetterDisplay")
    }
  }

  static let storageKey = "displayProvider"
}

/// Everything the rest of the app asks of a virtual-display backend.
///
/// Deliberately the exact surface `BetterDisplayService` already exposed - no
/// method here exists only for the CoreGraphics implementation's sake.
///
/// `setConnected` is keyed by name rather than by device because the shutdown
/// sweep (`ServerController.disconnectAllDisplays`) works off the known-device
/// name list, including screens left behind by a previous run.
nonisolated protocol VirtualDisplayProviding: AnyObject, Sendable {
  /// Whether this backend can be used at all right now. Read synchronously
  /// from SwiftUI bodies, so it must never block.
  var isAvailable: Bool { get }

  /// Re-probe availability. For BetterDisplay this is an HTTP round trip (and
  /// may launch the app); for CoreGraphics it is a class lookup.
  func refreshAvailability() async

  /// The display for this device, created and connected if needed.
  func ensureDisplay(for device: KnownDevice) async -> CGDirectDisplayID?

  /// Reshape an existing screen in place. False when it isn't there, or when
  /// the change can't be applied without recreating it - the caller then falls
  /// back to delete + create, which costs the screen its displayID.
  @discardableResult
  func updateDisplay(for device: KnownDevice) async -> Bool

  /// Remove the screen entirely (the device is being forgotten).
  func deleteDisplay(for device: KnownDevice) async

  /// Turn a screen off/on without forgetting the device it belongs to.
  func setConnected(name: String, on: Bool) async
}
