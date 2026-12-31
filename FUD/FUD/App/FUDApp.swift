import AppKit
import SwiftUI

// Quitting the app should also leave no virtual display attached.
final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationWillTerminate(_ notification: Notification) {
    ServerController.shared.disconnectAllDisplays(sync: true)
  }
}

@main
struct FUDApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  var body: some Scene {
    // Menu bar utility: the window lives under the status item instead of
    // the Dock (LSUIElement in Info.plist hides the Dock icon). SF Symbols
    // render as template images here - monochrome, adapting to the menu
    // bar appearance.
    MenuBarExtra {
      MainView().frame(width: 560, height: 620)
    } label: {
      MenuBarIcon()
    }
    .menuBarExtraStyle(.window)
  }
}

private struct MenuBarIcon: View {
  @ObservedObject var controller = ServerController.shared
  var body: some View {
    let streaming = controller.connectedClients.contains { $0.state == .streaming }
    Image(systemName: streaming ? "rectangle.inset.filled.on.rectangle" : "rectangle.on.rectangle")
  }
}
