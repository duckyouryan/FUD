
import AppKit
import SwiftUI

class WindowManager {
    static let shared = WindowManager()
    // Keyed by *device*, not by TCP link: a link is a connection that comes and
    // goes (and gets a new UUID every time), while the window belongs to the
    // device. Keying it by link meant a reconnect couldn't find the window that
    // was already open for that device - and the open one stayed bound to the
    // dead session, showing "Отключено" forever.
    private var windows: [String: NSWindow] = [:]
    private init() {}

    func openSettings(for session: ClientSession, controller: ServerController) {
        guard let deviceID = session.device?.id ?? session.client.deviceUUID else { return }
        // The app runs as a menu bar accessory (LSUIElement), and accessory
        // apps can't take focus - so opening/raising a settings window did
        // nothing visible. Become a regular app while any settings window is
        // up: it gets a Dock icon, can be focused and Cmd-Tabbed to, and
        // stops being something you forget about.
        NSApp.setActivationPolicy(.regular)

        if let w = windows[deviceID] {
            raise(w)
            return
        }

        let hc = NSHostingController(
            rootView: DeviceSettingsWindow(deviceID: deviceID, controller: controller))
        // NSWindow(contentViewController:) already opens at the content's
        // fitting size, which is all this window needs: the layout has a fixed
        // width and a deterministic height.
        //
        // Deliberately NOT `hc.sizingOptions = [.preferredContentSize]`. That
        // makes the window track the content while the content tracks the
        // window, and the two never settle: AppKit counts the re-layouts, and
        // at 115 it throws NSGenericException from inside the display cycle,
        // where nothing can catch it - the app aborts the moment the window
        // opens.
        let win = NSWindow(contentViewController: hc)
        win.title = String(localized: "\(session.client.name) — настройки")
        win.styleMask = [.titled, .closable, .resizable]
        win.contentMinSize = NSSize(width: DeviceSettingsMetrics.windowWidth, height: 360)
        win.center()
        win.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.windows.removeValue(forKey: deviceID)
            // Back to accessory once the last window is gone, otherwise the
            // Dock icon would linger for a menu bar app.
            if self.windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
        }
        windows[deviceID] = win
        raise(win)
    }

    private func raise(_ w: NSWindow) {
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAll() {
        windows.values.forEach { $0.close() }
        windows.removeAll()
        NSApp.setActivationPolicy(.accessory)
    }
}
