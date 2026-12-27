import Foundation
import CoreLocation
import CoreWLAN
import SystemConfiguration

/// Читает SSID через CoreWLAN (требует разрешения «Геолокация» — без него
/// система не отдаёт имя сети даже root-демонам) и сообщает демону, какая сеть
/// сейчас несёт трафик.
@MainActor
final class WiFiMonitor: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var authorization: CLAuthorizationStatus = CLLocationManager().authorizationStatus
    /// Имя, которое знает демон: SSID, псевдоним проводной сети или пусто.
    @Published var currentSSID: String = ""
    /// Тот же факт, но без потери смысла: интерфейс говорит, показывать ли
    /// «сети нет», «провод» или «имя скрыто разрешениями».
    @Published var kind: NetworkKind = .offline

    private let lm = CLLocationManager()
    private var timer: Timer?
    private var lastReport = ""
    var onSSIDChange: ((String) -> Void)?

    /// Немедленный опрос: после пробуждения и при открытии окна ждать 15 с
    /// до следующего тика нельзя — профиль новой сети всё это время не применён.
    func pollNow() {
        Task { @MainActor in self.poll() }
    }

    func start() {
        authorization = lm.authorizationStatus
        lm.delegate = self
        requestIfNeeded()
        timer?.invalidate()
        let t = Timer(timeInterval: 15, repeats: true) { _ in
            Task { @MainActor in self.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    func requestIfNeeded() {
        switch lm.authorizationStatus {
        case .notDetermined: lm.requestWhenInUseAuthorization()
        case .denied, .restricted: break
        default: break
        }
        authorization = lm.authorizationStatus
    }

    private func poll() {
        let iface = CWWiFiClient.shared().interface()
        let k = NetworkClassifier.classify(
            primary: primaryInterface(),
            wifiName: iface?.interfaceName ?? "",
            ssid: iface?.ssid() ?? "",
            wifiPowered: iface?.powerOn() ?? false)
        let name = NetworkClassifier.networkName(k)
        kind = k
        guard name != lastReport else { return }
        lastReport = name
        currentSSID = name
        onSSIDChange?(name)
    }

    /// Интерфейс маршрута по умолчанию — он несёт трафик, а не «первый
    /// поднявшийся». Берём из динамического стора системы: запускать ради этой
    /// строки `route` оказалось хрупко (в свежих macOS бинарник переехал в
    /// /sbin, Process падал, интерфейс считался пустым, и интерфейс врал
    /// «Wi-Fi не подключён» на машине, подключённой к сети).
    private func primaryInterface() -> String {
        if let fromStore = primaryInterfaceFromStore() { return fromStore }
        return primaryInterfaceFromRoute()
    }

    private func primaryInterfaceFromStore() -> String? {
        guard let ds = SCDynamicStoreCreate(nil, "Fortress.NET" as CFString, nil, nil) else { return nil }
        for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
            guard let value = SCDynamicStoreCopyValue(ds, key as CFString) as? [String: Any],
                  let iface = value["PrimaryInterface"] as? String, !iface.isEmpty else { continue }
            return iface
        }
        return nil
    }

    /// Запасной путь только тогда, когда стор не ответил.
    private func primaryInterfaceFromRoute() -> String {
        for path in ["/sbin/route", "/usr/sbin/route"] {
            guard FileManager.default.isExecutableFile(atPath: path) else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["-n", "get", "default"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { continue }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("interface:") {
                    return String(t.dropFirst("interface:".count)).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return ""
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.authorization = manager.authorizationStatus
            self.poll()
        }
    }
}
