import Foundation

/// Что за сеть сейчас несёт трафик — различаем «сети нет», «провод», «Wi-Fi с
/// именем» и «Wi-Fi без имени». Раньше эти четыре случая схлопывались в одну
/// строку, и приложение писало «Wi-Fi не подключён» на машине, подключённой
/// кабелем или к скрытой точке.
enum NetworkKind: Equatable {
    case offline
    case wired
    case wifi(name: String)
    /// Точка есть, имени нет: скрытая сеть либо запрет «Геолокации».
    case wifiAnonymous
    case tunnel(local: String)

    var isAnonymousWiFi: Bool { self == .wifiAnonymous }
}

enum NetworkClassifier {
    /// Проводный путь (кабель, Thunderbolt-мост) и Wi-Fi без имени система SSID
    /// не отдаёт. Демон оперирует именами сетей, поэтому обе ситуации приходят
    /// под стабильным псевдонимом: профиль для незнакомых применяется сам, а
    /// доверить сеть можно тем же «Доверить эту сеть».
    static let wiredName = "Проводная сеть"
    static let unnamedWiFiName = "Wi-Fi без имени"

    /// Туннели — не интерфейс доступа: под VPN дом остаётся домом.
    static let tunnelPrefixes = ["utun", "ppp", "ipsec", "pktap", "stf", "gif", "awdl", "llw", "anpi"]

    static func classify(primary: String, wifiName: String, ssid: String,
                         wifiPowered: Bool = false) -> NetworkKind {
        guard !primary.isEmpty else { return .offline }
        if tunnelPrefixes.contains(where: { primary.hasPrefix($0) }) {
            // VPN поверх провода: SSID пуст, но связь есть. Отдавать демону ""
            // нельзя — он трактует это как «сети нет» и включает базовый
            // профиль (trusted) вместо профиля незнакомой сети.
            if !ssid.isEmpty { return .tunnel(local: ssid) }
            return .tunnel(local: wifiPowered ? unnamedWiFiName : wiredName)
        }
        if !wifiName.isEmpty, primary == wifiName {
            return ssid.isEmpty ? .wifiAnonymous : .wifi(name: ssid)
        }
        return .wired
    }

    /// Что сообщить демону: SSID, псевдоним сети или пустую строку (связи нет).
    static func networkName(_ kind: NetworkKind) -> String {
        switch kind {
        case .offline: return ""
        case .wired: return wiredName
        case .wifi(let name): return name
        case .wifiAnonymous: return unnamedWiFiName
        case .tunnel(let local): return local
        }
    }

    /// Старый вход тестов и вызовов: классификация + имя одним шагом.
    static func networkName(primary: String, wifiName: String, ssid: String,
                            wifiPowered: Bool = false) -> String {
        networkName(classify(primary: primary, wifiName: wifiName, ssid: ssid,
                             wifiPowered: wifiPowered))
    }
}
