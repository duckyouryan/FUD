
import Foundation

enum ClientState: String, Codable, Equatable {
    case discovered, connecting, authenticating, authenticated, streaming, paused, disconnected

    var displayName: String {
        switch self {
        case .discovered: return String(localized: "Обнаружено")
        case .connecting: return String(localized: "Подключение…")
        case .authenticating: return String(localized: "Ожидает PIN")
        case .authenticated: return String(localized: "Готово")
        case .streaming: return String(localized: "Трансляция")
        case .paused: return String(localized: "Пауза")
        case .disconnected: return String(localized: "Отключено")
        }
    }
}
