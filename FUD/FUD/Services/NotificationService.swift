import Foundation
import UserNotifications

@MainActor
class NotificationService {
  static let shared = NotificationService()

  private var hasPermission = false

  private init() {
    Task {
      await requestPermission()
    }
  }

  func requestPermission() async {
    do {
      hasPermission = try await UNUserNotificationCenter.current().requestAuthorization(options: [
        .alert, .sound,
      ])
    } catch {
      Log.info("[Notifications] Failed to request permission: \(error)")
    }
  }

  func notifyClientConnected(name: String, via connectionType: String) {
    guard hasPermission else { return }

    let content = UNMutableNotificationContent()
    content.title = String(localized: "Устройство подключено")
    content.body = String(localized: "\(name) подключено по \(connectionType)")
    content.sound = .default

    let request = UNNotificationRequest(
      identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { error in
      if let error = error {
        Log.info("[Notifications] Failed to deliver: \(error)")
      }
    }
  }

  func notifyClientDisconnected(name: String) {
    guard hasPermission else { return }

    let content = UNMutableNotificationContent()
    content.title = String(localized: "Устройство отключено")
    content.body = String(localized: "\(name) отключено")
    content.sound = .default

    let request = UNNotificationRequest(
      identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { error in
      if let error = error {
        Log.info("[Notifications] Failed to deliver: \(error)")
      }
    }
  }

  func notifyClientSwitchedConnection(name: String, from oldType: String, to newType: String) {
    guard hasPermission else { return }

    let content = UNMutableNotificationContent()
    content.title = String(localized: "Соединение переключено")
    content.body = String(localized: "\(name) переключено с \(oldType) на \(newType)")
    content.sound = .default

    let request = UNNotificationRequest(
      identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { error in
      if let error = error {
        Log.info("[Notifications] Failed to deliver: \(error)")
      }
    }
  }
}
