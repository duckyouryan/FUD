import CoreGraphics
import Foundation

// MARK: - CoreGraphics SPI
//
// `CGVirtualDisplay` and friends are private Objective-C classes inside
// CoreGraphics - the same ones BetterDisplay itself drives. They are ordinary
// user-space objects at the level of the public CGDisplay* functions: no kext,
// no DriverKit extension, no entitlement, no SIP change. What "private" costs
// us is that nothing is declared in a header, so the declarations below are
// ours and nothing checks them at compile time.
//
// Everything therefore goes through `spiPresent`, which verifies at runtime
// that the classes exist AND respond to the selectors used here. A macOS
// release that renames any of them turns this provider "N/A" in the UI instead
// of trapping, and BetterDisplay stays selectable.
//
// Verified present on macOS 26.5:
//   CGVirtualDisplayDescriptor, CGVirtualDisplaySettings, CGVirtualDisplayMode
//   initWithDescriptor:, initWithWidth:height:refreshRate:, applySettings:,
//   setMaxPixelsWide:, setMaxPixelsHigh:, setSizeInMillimeters:, setSerialNum:,
//   setProductID:, setVendorID:, setModes:, setHiDPI:, setRotation:,
//   setDispatchQueue:, setTerminationHandler:

@objc private nonisolated protocol CGVDDescriptor {
  var name: String { get set }
  var maxPixelsWide: UInt32 { get set }
  var maxPixelsHigh: UInt32 { get set }
  var sizeInMillimeters: CGSize { get set }
  var serialNum: UInt32 { get set }
  var productID: UInt32 { get set }
  var vendorID: UInt32 { get set }
}

@objc private nonisolated protocol CGVDSettings {
  var modes: [AnyObject] { get set }
  var rotation: UInt32 { get set }
  // Not a BOOL: the property is an unsigned int, and the mode list is then
  // read as pixel dimensions with the desktop laid out at half that in points.
  var hiDPI: UInt32 { get set }
}

@objc private nonisolated protocol CGVDDisplay {
  var displayID: UInt32 { get }
  func applySettings(_ settings: AnyObject) -> Bool
}

// objc_msgSend isn't exposed to Swift, and `perform(_:with:)` can't carry the
// three arguments (two ints and a double) that the mode initialiser takes. A
// dlsym'd function pointer, cast to the exact signature, gets the calling
// convention right for both.
// nonisolated(unsafe): a raw pointer isn't Sendable, but this one is a
// function address resolved once at startup and never written again.
private nonisolated(unsafe) let objcMsgSend: UnsafeMutableRawPointer? =
  dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")  // RTLD_DEFAULT

private typealias AllocFn = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
private typealias InitObjFn = @convention(c) (AnyObject, Selector, AnyObject?) -> Unmanaged<
  AnyObject
>?
private typealias InitModeFn = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) ->
  Unmanaged<AnyObject>?
private typealias SetObjFn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void

/// `[Cls alloc]`, left unbalanced on purpose: the +1 it returns is consumed by
/// the `init...` that follows (ObjC init family semantics). `takeUnretained`
/// adds a separate reference for Swift to manage while we hand it over.
private nonisolated func allocInstance(_ cls: AnyClass) -> AnyObject? {
  guard let m = objcMsgSend else { return nil }
  return unsafeBitCast(m, to: AllocFn.self)(cls, NSSelectorFromString("alloc"))?
    .takeUnretainedValue()
}

private nonisolated func makeVirtualDisplay(descriptor: AnyObject) -> AnyObject? {
  guard let cls = NSClassFromString("CGVirtualDisplay"), let raw = allocInstance(cls),
    let m = objcMsgSend
  else { return nil }
  return unsafeBitCast(m, to: InitObjFn.self)(
    raw, NSSelectorFromString("initWithDescriptor:"), descriptor)?.takeRetainedValue()
}

private nonisolated func makeMode(width: Int, height: Int, refreshRate: Double) -> AnyObject? {
  guard let cls = NSClassFromString("CGVirtualDisplayMode"), let raw = allocInstance(cls),
    let m = objcMsgSend
  else { return nil }
  return unsafeBitCast(m, to: InitModeFn.self)(
    raw, NSSelectorFromString("initWithWidth:height:refreshRate:"),
    UInt32(width), UInt32(height), refreshRate)?.takeRetainedValue()
}

private nonisolated func setObject(_ target: AnyObject, _ selector: String, _ value: AnyObject?) {
  let sel = NSSelectorFromString(selector)
  guard let obj = target as? NSObject, obj.responds(to: sel), let m = objcMsgSend else { return }
  unsafeBitCast(m, to: SetObjFn.self)(target, sel, value)
}

// MARK: - Service

/// Virtual displays created directly through CoreGraphics.
///
/// Compared with the BetterDisplay path this has no availability dance at all:
/// creation is synchronous and hands back a `CGDirectDisplayID` on the spot, so
/// there is nothing to poll, no "did it answer" ambiguity, and no second
/// application to keep alive. The mode list is ours too, which removes the
/// "macOS picks whichever mode it considers largest" problem that `applyMode`
/// exists to work around on the other side.
nonisolated final class CGVirtualDisplayService: VirtualDisplayProviding, @unchecked Sendable {
  static let shared = CGVirtualDisplayService()

  private struct Entry {
    /// The live CGVirtualDisplay. Releasing it removes the screen - that *is*
    /// the "disconnect" operation here, there is no separate off switch.
    let display: AnyObject
    /// Fixed at creation: modes may not exceed it, so a larger request means
    /// the screen has to be rebuilt.
    let maxPixels: (w: Int, h: Int)
    var geometry: Geometry
  }

  /// The two halves of a HiDPI screen, which are *not* interchangeable here:
  ///
  ///  - a `CGVirtualDisplayMode` is stated in POINTS - the size macOS lays the
  ///    desktop out at;
  ///  - the descriptor's `maxPixelsWide/High` are PIXELS, and must leave room
  ///    for the 2x backing store, i.e. twice the mode.
  ///
  /// Passing pixels as the mode is what silently disables HiDPI: the screen
  /// then registers as a plain 2048x1536 panel and macOS only offers scaled
  /// (stretched) resolutions off it, with the one synthesized Retina pair
  /// landing at 800x600 instead of the 1024x768 the panel actually wants.
  private struct Geometry: Equatable {
    let pointWidth: Int
    let pointHeight: Int
    let hiDPI: Bool
    let refreshRate: Double

    var pixelWidth: Int { hiDPI ? pointWidth * 2 : pointWidth }
    var pixelHeight: Int { hiDPI ? pointHeight * 2 : pointHeight }
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  /// Where CoreGraphics delivers the termination callback.
  private let callbackQueue = DispatchQueue(label: "virtualdisplay.cg", qos: .utility)

  private init() {}

  /// The lock is only ever held across plain dictionary work, never across an
  /// await - taking `lock.lock()` directly inside an async function is what
  /// Swift warns about, so every critical section goes through here.
  private func withLock<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  // MARK: Availability

  /// Checked once: the classes are either in this build of macOS or they
  /// aren't. Selector checks included, so a rename is caught too.
  private static let spiPresent: Bool = {
    guard objcMsgSend != nil,
      let desc = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
      let settings = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
      NSClassFromString("CGVirtualDisplayMode") != nil,
      let display = NSClassFromString("CGVirtualDisplay")
    else { return false }

    let d = desc.init(), s = settings.init()
    let descSelectors = [
      "setName:", "setMaxPixelsWide:", "setMaxPixelsHigh:", "setSizeInMillimeters:",
      "setSerialNum:", "setProductID:", "setVendorID:",
    ]
    let settingsSelectors = ["setModes:", "setHiDPI:", "setRotation:"]
    guard descSelectors.allSatisfy({ d.responds(to: NSSelectorFromString($0)) }),
      settingsSelectors.allSatisfy({ s.responds(to: NSSelectorFromString($0)) }),
      display.instancesRespond(to: NSSelectorFromString("initWithDescriptor:")),
      display.instancesRespond(to: NSSelectorFromString("applySettings:")),
      display.instancesRespond(to: NSSelectorFromString("displayID"))
    else {
      Log.warn("[Display] CGVirtualDisplay SPI present but changed shape - provider unavailable")
      return false
    }
    return true
  }()

  var isAvailable: Bool { Self.spiPresent }

  func refreshAvailability() async {}

  // MARK: Lifecycle

  func ensureDisplay(for device: KnownDevice) async -> CGDirectDisplayID? {
    guard isAvailable else { return nil }
    let name = device.betterDisplayName
    let wanted = Self.geometry(for: device)

    if let entry = withLock({ entries[name] }) {
      let id = Self.displayID(of: entry.display)
      if id != 0 {
        // Alive already. Reshape in place when the settings moved since it was
        // created; only a size beyond the descriptor's ceiling forces a rebuild.
        if entry.geometry == wanted { return id }
        let fits =
          wanted.pixelWidth <= entry.maxPixels.w && wanted.pixelHeight <= entry.maxPixels.h
        if fits, await updateDisplay(for: device) { return id }
        await deleteDisplay(for: device)
      } else {
        // WindowServer took it away without telling us (logout, crash).
        withLock { _ = entries.removeValue(forKey: name) }
      }
    }

    return await create(device, name: name, geometry: wanted)
  }

  private func create(_ device: KnownDevice, name: String, geometry g: Geometry) async
    -> CGDirectDisplayID?
  {
    guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type
    else { return nil }
    let descriptor = descClass.init()
    let d = unsafeBitCast(descriptor, to: CGVDDescriptor.self)
    d.name = name
    // Pixels: the backing store the mode above is rendered into. With HiDPI
    // this is twice the mode - too small a ceiling and the 2x variant simply
    // isn't offered.
    d.maxPixelsWide = UInt32(g.pixelWidth)
    d.maxPixelsHigh = UInt32(g.pixelHeight)
    d.sizeInMillimeters = Self.physicalSize(for: device)
    // Stable across recreation, derived from the device UUID: macOS keys a
    // display's identity (and therefore the window arrangement it remembers)
    // off vendor/product/serial. Random values here would scatter the windows
    // every time the screen came back - the exact problem the disconnect grace
    // period exists to avoid.
    d.vendorID = Self.vendorID
    d.productID = Self.hash(device.id)
    d.serialNum = Self.hash(device.id + ":serial")

    // Optional extras - present on current macOS, guarded because they are the
    // most likely part of this SPI to move.
    setObject(descriptor, "setDispatchQueue:", callbackQueue)
    let onTerminate: @convention(block) (AnyObject?, AnyObject?) -> Void = { [weak self] _, _ in
      Log.warn("[Display] '\(name)' was terminated by the system")
      self?.forget(name)
    }
    setObject(descriptor, "setTerminationHandler:", unsafeBitCast(onTerminate, to: AnyObject.self))

    guard let display = makeVirtualDisplay(descriptor: descriptor) else {
      Log.error("[Display] CGVirtualDisplay init failed for '\(name)'")
      return nil
    }
    guard Self.apply(g, to: display) else {
      Log.error("[Display] applySettings failed for '\(name)' at \(g.pixelWidth)x\(g.pixelHeight)")
      return nil
    }

    // Normally valid immediately; the wait is for the case where WindowServer
    // hasn't finished attaching it yet.
    var id = Self.displayID(of: display)
    for _ in 0..<10 where id == 0 {
      try? await Task.sleep(for: .seconds(0.1))
      id = Self.displayID(of: display)
    }
    guard id != 0 else {
      // Dropping `display` here is what removes the half-built screen.
      Log.error("[Display] '\(name)' never reported a displayID")
      return nil
    }

    withLock {
      entries[name] = Entry(
        display: display, maxPixels: (g.pixelWidth, g.pixelHeight), geometry: g)
    }
    Log.info(
      "[Display] created '\(name)' \(g.pointWidth)x\(g.pointHeight) pt"
        + " / \(g.pixelWidth)x\(g.pixelHeight) px"
        + " HiDPI \(g.hiDPI ? "on" : "off") -> displayID \(id)")
    return id
  }

  @discardableResult
  func updateDisplay(for device: KnownDevice) async -> Bool {
    guard isAvailable else { return false }
    let name = device.betterDisplayName
    let wanted = Self.geometry(for: device)

    guard let entry = withLock({ entries[name] }) else { return false }
    let display = entry.display
    let maxPixels = entry.maxPixels

    guard wanted.pixelWidth <= maxPixels.w, wanted.pixelHeight <= maxPixels.h else {
      // The descriptor's ceiling is fixed at creation, so growing past it is
      // the one change that genuinely needs a new screen.
      Log.info(
        "[Display] '\(name)' needs \(wanted.pixelWidth)x\(wanted.pixelHeight), above its "
          + "\(maxPixels.w)x\(maxPixels.h) ceiling - recreating")
      return false
    }
    guard Self.apply(wanted, to: display) else {
      Log.warn("[Display] in-place update of '\(name)' failed")
      return false
    }
    withLock { entries[name]?.geometry = wanted }
    return true
  }

  func deleteDisplay(for device: KnownDevice) async {
    forget(device.betterDisplayName)
  }

  /// Only `on: false` is ever asked for from outside (see the protocol). There
  /// is no disconnected-but-remembered state here: the screen exists exactly as
  /// long as the object does, and `ensureDisplay` is the way back.
  func setConnected(name: String, on: Bool) async {
    guard isAvailable else { return }
    if on {
      Log.debug("[Display] '\(name)' connect requested - handled by ensureDisplay, ignoring")
      return
    }
    forget(name)
  }

  private func forget(_ name: String) {
    let existed = withLock { entries.removeValue(forKey: name) != nil }
    if existed { Log.info("[Display] removed '\(name)'") }
  }

  // MARK: Geometry

  /// One mode, exactly the one we want. `displayResolution` is already the
  /// desktop size in points (halved when HiDPI is on), and `captureResolution`
  /// is the same thing in pixels - which is exactly the point/pixel pair this
  /// SPI wants, so the two sides agree by construction and capture asks
  /// ScreenCaptureKit for the same buffer the screen actually has.
  private static func geometry(for device: KnownDevice) -> Geometry {
    let pt = device.displayResolution
    return Geometry(
      pointWidth: max(2, pt.width), pointHeight: max(2, pt.height),
      hiDPI: device.settings.useHiDPI,
      refreshRate: Double(min(DeviceStreamSettings.maxFps, max(1, device.settings.fps))))
  }

  private static func apply(_ g: Geometry, to display: AnyObject) -> Bool {
    guard let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
      // Points, not pixels - see Geometry.
      let mode = makeMode(width: g.pointWidth, height: g.pointHeight, refreshRate: g.refreshRate)
    else { return false }
    let settings = settingsClass.init()
    let s = unsafeBitCast(settings, to: CGVDSettings.self)
    s.modes = [mode]
    s.rotation = 0
    s.hiDPI = g.hiDPI ? 1 : 0
    return unsafeBitCast(display, to: CGVDDisplay.self).applySettings(settings)
  }

  private static func displayID(of display: AnyObject) -> CGDirectDisplayID {
    unsafeBitCast(display, to: CGVDDisplay.self).displayID
  }

  /// Physical size from the device's own diagonal, so macOS reports a sane
  /// point-per-inch for the screen instead of guessing.
  private static func physicalSize(for device: KnownDevice) -> CGSize {
    let px = device.captureResolution
    let diagonalMM = max(1.0, device.screenDiagonal) * 25.4
    let hyp = (Double(px.width) * Double(px.width) + Double(px.height) * Double(px.height))
      .squareRoot()
    guard hyp > 0 else { return CGSize(width: 300, height: 200) }
    return CGSize(
      width: diagonalMM * Double(px.width) / hyp,
      height: diagonalMM * Double(px.height) / hyp)
  }

  /// Not a real registered vendor - just a constant that isn't zero, so every
  /// screen this app makes is recognisably ours.
  private static let vendorID: UInt32 = 0x0F0D

  private static func hash(_ s: String) -> UInt32 {
    var h: UInt32 = 2_166_136_261
    for byte in s.utf8 { h = (h ^ UInt32(byte)) &* 16_777_619 }
    // Keep it inside 16 bits: product/serial are EDID fields and oversized
    // values there have been known to confuse display-arrangement code.
    return h & 0xFFFF
  }
}
