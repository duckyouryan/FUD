
import AppKit
import CoreGraphics
import Foundation

// Deliberately not MainActor-isolated (the project defaults to MainActor):
// every method here is a BetterDisplay HTTP round trip and is awaited from
// background work (pipeline start/stop, settings changes).
nonisolated final class BetterDisplayService: VirtualDisplayProviding, @unchecked Sendable {
    static let shared = BetterDisplayService()
    private let baseURL: String
    private var cache: [String: CGDirectDisplayID] = [:]
    private let lock = NSLock()
    // `isAvailable` specifically stays behind a plain lock rather than
    // actor isolation, because MainView reads it synchronously in its view
    // body (the status dot) - an actor-isolated property would need an
    // `await` there, which a SwiftUI `body` can't do. Every other bit of
    // state here only matters within a single async call chain, so it
    // doesn't need the same treatment.
    private var _isAvailable = false
    private(set) var isAvailable: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isAvailable }
        set { lock.lock(); _isAvailable = newValue; lock.unlock() }
    }
    private var lastLaunchAttempt: Date = .distantPast

    /// NSLock's lock()/unlock() are unavailable from async contexts - an await
    /// between them would resume on a different thread, and NSLock ownership is
    /// thread-bound. Nothing here awaits while holding it, but the compiler
    /// can't know that, and in Swift 6 it is an error rather than a warning.
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private init() {
        baseURL = "http://localhost:55777"
        Task { await checkAvail() }
    }

    /// `VirtualDisplayProviding`: re-probe, launching BetterDisplay if it is
    /// installed but not running. Called when a provider is selected in the UI
    /// and before a pipeline start that found `isAvailable` false.
    func refreshAvailability() async { await checkAvail() }

    private func ping() async -> Bool {
        guard let url = URL(string: "\(baseURL)/help") else { return false }
        guard let (_, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 3))
        else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    // If BetterDisplay isn't answering, try to launch it from /Applications
    // ourselves (in the background, without stealing focus) and wait for its
    // HTTP API to come up.
    private func checkAvail() async {
        if await ping() { isAvailable = true; return }

        let appURL = URL(fileURLWithPath: "/Applications/BetterDisplay.app")
        // Rate-limit launch attempts: don't respawn it on every re-probe
        // if the user quit it on purpose or it keeps failing to start.
        let mayLaunch = withLock { () -> Bool in
            let may = Date().timeIntervalSince(lastLaunchAttempt) > 30
            if may { lastLaunchAttempt = Date() }
            return may
        }

        guard mayLaunch, FileManager.default.fileExists(atPath: appURL.path) else {
            isAvailable = false
            return
        }

        Log.info("[BetterDisplay] not responding - launching \(appURL.path)")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, err in
            if let err = err { Log.error("[BetterDisplay] launch failed: \(err)") }
        }
        // First launch can take a while (permissions, driver init).
        for _ in 0..<30 {
            try? await Task.sleep(for: .seconds(0.5))
            if await ping() { isAvailable = true; return }
        }
        isAvailable = false
    }

    func ensureDisplay(for device: KnownDevice) async -> CGDirectDisplayID? {
        // The init-time availability probe is async; a client connecting
        // within the first ~seconds after launch used to hit isAvailable ==
        // false and silently never get a pipeline. Re-probe on demand.
        if !isAvailable { await checkAvail() }
        guard isAvailable else { return nil }
        let name = device.betterDisplayName

        // Deliberately no cached-ID fast path. A CGDirectDisplayID is not
        // stable across a display disconnect/reconnect, and `online(id)` only
        // says "some display has this ID" - not "*this device's* display does".
        // After BetterDisplay reshuffled IDs, a cached value could name another
        // device's screen, which is how two devices ended up streaming the
        // same picture. Always resolve through the name instead; it is one
        // local HTTP round-trip and only happens at pipeline start.
        if let id = await getId(name) {
            cacheSet(id, device.id)
            return id
        }

        switch await displayExists(name) {
        case .yes:
            // Exists but has no usable ID yet - it is disconnected. Connect it
            // and wait for BetterDisplay to publish an ID.
            await setConn(name, true)
            for _ in 1...12 {
                try? await Task.sleep(for: .seconds(0.3))
                if let id = await getId(name) { cacheSet(id, device.id); return id }
            }
            Log.error("[BetterDisplay] '\(name)' exists but never reported a displayID")
            return nil

        case .unknown:
            // The query itself failed (BetterDisplay busy, HTTP timed out).
            // Creating here is what produced duplicate same-named virtual
            // screens: the display was there all along, we just couldn't see
            // it. Bail out and let the next attempt retry.
            Log.warn("[BetterDisplay] could not determine whether '\(name)' exists - not creating")
            return nil

        case .no:
            guard await create(device) else {
                Log.error("[BetterDisplay] create failed for '\(name)'")
                return nil
            }
            await setConn(name, true)
            for _ in 1...20 {
                try? await Task.sleep(for: .seconds(0.3))
                if let id = await getId(name) {
                    await applyMode(for: device)
                    cacheSet(id, device.id)
                    return id
                }
            }
            Log.error("[BetterDisplay] created '\(name)' but it never reported a displayID")
            return nil
        }
    }

    /// Reconfigures an existing virtual screen in place. `resolutionList`,
    /// `virtualScreenHiDPI` and `useResolutionList` are all settable on a live
    /// screen, so a size change does not need the delete/recreate cycle - which
    /// is what handed the screen a new displayID and let macOS reshuffle the
    /// desktops. Returns false if the screen isn't there to update.
    @discardableResult
    func updateDisplay(for device: KnownDevice) async -> Bool {
        guard isAvailable else { return false }
        let r = device.displayResolution
        let reply = await req("set", [
            "name": device.betterDisplayName,
            "useResolutionList": "on",
            "resolutionList": "\(r.width)x\(r.height)",
            "virtualScreenHiDPI": device.settings.useHiDPI ? "on" : "off",
        ])
        guard reply.ok else {
            Log.warn("[BetterDisplay] in-place update of '\(device.betterDisplayName)' to "
                + "\(r.width)x\(r.height) failed: "
                + reply.body.trimmingCharacters(in: .whitespacesAndNewlines))
            return false
        }
        await applyMode(for: device)
        return true
    }

    /// Selects the mode we actually want. Without this the screen comes up on
    /// whatever macOS considers largest - with HiDPI enabled the list contains
    /// both a LoDPI and a HiDPI variant, and the native-sized LoDPI one wins,
    /// so the resolution had to be halved by hand in BetterDisplay's settings
    /// after every create.
    func applyMode(for device: KnownDevice) async {
        guard isAvailable else { return }
        let r = device.displayResolution
        let reply = await req("set", [
            "name": device.betterDisplayName,
            "resolution": "\(r.width)x\(r.height)",
            "hiDPI": device.settings.useHiDPI ? "on" : "off",
        ])
        if !reply.ok {
            Log.warn("[BetterDisplay] could not select \(r.width)x\(r.height) "
                + "(HiDPI \(device.settings.useHiDPI ? "on" : "off")) on "
                + "'\(device.betterDisplayName)': "
                + reply.body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func deleteDisplay(for device: KnownDevice) async {
        guard isAvailable else { return }
        _ = await req("discard", ["name": device.betterDisplayName, "type": "VirtualScreen"])
        withLock { _ = cache.removeValue(forKey: device.id) }
    }

    /// `name` is matched exactly - a substring match here could connect or
    /// disconnect another device's virtual screen.
    func setConnected(name: String, on: Bool) async {
        guard isAvailable else { return }
        _ = await req("set", ["name": name, "connected": on ? "on" : "off"])
    }

    private func cacheSet(_ id: CGDirectDisplayID, _ devId: String) { lock.lock(); cache[devId] = id; lock.unlock() }
    private func setConn(_ n: String, _ on: Bool) async { _ = await req("set", ["name": n, "connected": on ? "on" : "off"]) }

    private func create(_ d: KnownDevice) async -> Bool {
        let r = d.displayResolution
        let reply = await req("create", ["type":"VirtualScreen","virtualScreenName":d.betterDisplayName,
            "aspectWidth":"\(d.aspectRatio.width)","aspectHeight":"\(d.aspectRatio.height)",
            "useResolutionList":"on","resolutionList":"\(r.width)x\(r.height)",
            "sizeInch":String(format:"%.1f",d.screenDiagonal),
            "virtualScreenHiDPI":d.settings.useHiDPI ? "on":"off"])
        if !reply.ok {
            // The requested resolution is the usual reason - say which one, so
            // an over-large work area is obvious from the log alone.
            Log.error("[BetterDisplay] create '\(d.betterDisplayName)' at "
                + "\(r.width)x\(r.height) (HiDPI \(d.settings.useHiDPI ? "on" : "off")) "
                + "rejected: \(reply.body.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return reply.ok
    }

    /// Returns displayID, only if > 0 (display connected and has an ID).
    ///
    /// Uses `name` (exact) rather than `nameLike` (case-insensitive substring):
    /// a substring match can hit several screens at once, and the old code took
    /// whichever the response happened to list first, so a device could be
    /// handed a display belonging to another one.
    private func getId(_ name: String) async -> CGDirectDisplayID? {
        guard case .ok(let txt) = await query(name) else { return nil }
        // BetterDisplay answers a multi-match as "46,46" / "46,12". Identical
        // values are harmless (a duplicate entry for the same screen); genuinely
        // different ones mean the name is ambiguous and picking either would be
        // a guess.
        let ids = Set(
            txt.split(separator: ",").compactMap {
                UInt32($0.trimmingCharacters(in: .whitespaces))
            })
        let usable = ids.filter { $0 != 0 }
        guard let only = usable.first else { return nil }
        guard usable.count == 1 else {
            Log.error(
                "[BetterDisplay] '\(name)' resolves to several displays "
                    + "(\(usable.sorted().map(String.init).joined(separator: ", "))) - "
                    + "refusing to guess; remove the duplicate virtual screen")
            return nil
        }
        return only
    }

    private enum Existence { case yes, no, unknown }

    /// Whether a display with this exact name exists (even when disconnected,
    /// i.e. displayID 0). `unknown` means the query failed and the caller must
    /// NOT assume absence - doing so created duplicate same-named screens.
    private func displayExists(_ name: String) async -> Existence {
        switch await query(name) {
        case .failed: return .unknown
        case .ok(let txt):
            if txt.isEmpty || txt.lowercased().contains("fail") { return .no }
            let numeric = txt.split(separator: ",").contains {
                UInt32($0.trimmingCharacters(in: .whitespaces)) != nil
            }
            return numeric ? .yes : .no
        }
    }

    private enum Reply { case ok(String), failed }

    private func query(_ name: String) async -> Reply {
        // BetterDisplay answers "Failed." *with a non-2xx status* when no
        // display matches the name. That is a definitive answer - the display
        // does not exist - so it must not be confused with "the query itself
        // failed". Keying off the status alone made a deleted display
        // impossible to recreate: every attempt read as `unknown`, which the
        // caller refuses to create from, so the device never got a screen
        // again. Only the absence of any reply counts as unknown.
        let r = await req("get", ["name": name, "identifier": "displayID"])
        guard r.responded else { return .failed }
        return .ok(r.body.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// - responded: BetterDisplay answered at all, whatever the status. False
    ///   only when it is unreachable or timed out.
    /// - ok: the answer was a 2xx.
    /// - body: response text; "Failed." is BetterDisplay's way of saying the
    ///   operation did not apply (e.g. no display by that name).
    private func req(_ op: String, _ p: [String: String]) async -> (ok: Bool, responded: Bool, body: String) {
        guard var c = URLComponents(string: "\(baseURL)/\(op)") else { return (false, false, "") }
        c.queryItems = p.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = c.url else { return (false, false, "") }
        Log.debug("[BD-HTTP] \(url.absoluteString)")
        guard let (data, response) = try? await URLSession.shared.data(
            for: URLRequest(url: url, timeoutInterval: 5))
        else {
            Log.debug("[BD-HTTP] ok=false responded=false response=''")
            return (false, false, "")
        }
        let http = response as? HTTPURLResponse
        let ok = http.map { (200...299).contains($0.statusCode) } ?? false
        let txt = String(data: data, encoding: .utf8) ?? ""
        Log.debug("[BD-HTTP] ok=\(ok) responded=true response='\(txt.prefix(100))'")
        return (ok, true, txt)
    }

    private func online(_ id: CGDirectDisplayID) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var c: UInt32 = 0
        CGGetActiveDisplayList(UInt32(ids.count), &ids, &c)
        return ids.prefix(Int(c)).contains(id)
    }
}
