import Foundation
import SwiftUI
import Combine

struct FortressStatus {
    var enabled = false
    var profile = "trusted"
    var appliedProfile = "trusted"
    var ssid = ""
    var networkProfiles: [String: String] = [:]
    var knownNetworks: [String] = []
    var unknownProfile = "strict"
    var autoUpdate = true
    var lists: [String] = []
    var blockAds = false
    var domains: [String] = []
    var anchorLoaded = false
    var blockEvaluations = 0
    var pfEnabled = false
    var seedFileExists = false
    var adsCount = 0
    var listDomains = 0
    var totalDomains = 0
    /// Есть ли демон на машине. Обновляется раз за опрос, а не при каждой
    /// перерисовке трея: раньше `fileExists` дёргался на каждый redraw.
    var installed = false
    /// Сколько секунд назад демон реально загружал внешние списки (-1 — ещё не загружал).
    var lastListFetchAge = -1
    var adsRefreshFailed = false
    var listFailures = 0
    var fetchingLists = false
    var rebuildingAds = false
}

/// Результат живой проверки: трафик действительно не проходит, а не «правила загружены».
struct SelfTestResult {
    enum Verdict: String {
        case ok, broken, inconclusive, off, overblock
    }

    var verdict: Verdict = .inconclusive
    var detail = ""
    var blockedAddress = ""
    var controlAddress = ""
    var guardFailed: [String] = []
    var ruleHits: Int?
    var blockAddresses: Int?

    init?(_ r: [String: Any]) {
        guard (r["ok"] as? Bool) == true else { return nil }
        verdict = Verdict(rawValue: (r["verdict"] as? String) ?? "") ?? .inconclusive
        detail = (r["detail"] as? String) ?? ""
        blockedAddress = (r["blockedAddress"] as? String) ?? ""
        controlAddress = (r["controlAddress"] as? String) ?? ""
        guardFailed = (r["guardFailed"] as? [String]) ?? []
        ruleHits = r["ruleHits"] as? Int
        blockAddresses = r["blockAddresses"] as? Int
        if verdict == .overblock && blockAddresses == nil {
            verdict = .inconclusive
            detail = "Старая версия службы не проверила правила pf. Обновите службу Fortress."
        }
    }

    var icon: String {
        switch verdict {
        case .ok: return "checkmark.seal.fill"
        case .broken: return "xmark.seal.fill"
        case .overblock: return "exclamationmark.triangle.fill"
        case .inconclusive: return "questionmark.seal"
        case .off: return "pause.circle"
        }
    }

    var tint: Color {
        switch verdict {
        case .ok: return .green
        case .broken, .overblock: return .red
        default: return .orange
        }
    }

    var headline: String {
        switch verdict {
        case .ok: return "Защита работает"
        case .broken: return "Фильтрация не работает"
        case .overblock: return "Возможная блокировка сервиса"
        case .inconclusive: return "Проверить не удалось"
        case .off: return "Защита выключена"
        }
    }

    var summary: String {
        var lines = [detail]
        if !blockedAddress.isEmpty { lines.append("Адрес из списка блокировки: \(blockedAddress)") }
        if !controlAddress.isEmpty { lines.append("Контрольный адрес: \(controlAddress)") }
        if let ruleHits { lines.append("Срабатываний за время пробы: \(ruleHits)") }
        if let blockAddresses { lines.append("Адресов в ядре: \(blockAddresses)") }
        if !guardFailed.isEmpty { lines.append("Нет ответа: " + guardFailed.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }
}

/// UI-состояние окон (вместо @State — SwiftUI-макросы недоступны в CLT-тулчейне).
@MainActor
final class UIState: ObservableObject {
    enum Section: String, CaseIterable {
        case overview = "Обзор", networks = "Сети", ads = "Реклама", connections = "Соединения"

        var symbol: String {
            switch self {
            case .overview: return "shield.lefthalf.filled"
            case .networks: return "wifi"
            case .ads: return "nosign"
            case .connections: return "waveform.path.ecg"
            }
        }
    }
    @Published var connectionFilter = ""
    @Published var section: Section = .overview
    @Published var newDomains = ""
    @Published var listsText = ""
    @Published var listsLoaded = false
    /// Пользователь правил текст — опрос не должен затирать ввод.
    @Published var listsDirty = false
}

@MainActor
final class AppModel: ObservableObject {
    @Published var connected = false
    @Published var status = FortressStatus()
    @Published var statesUnavailable = false
    @Published var statesTotal = 0
    @Published var statesSample: [String] = []
    @Published var busyMessage: String?
    @Published var lastError: String?
    @Published var showInstallPage = false
    @Published var showInstallSheet = false
    /// Пользователь закрыл страницу установки вручную — не показываем её снова
    /// на каждом опросе, пока демон не появится.
    @Published var installDismissed = false
    /// Ошибка последнего опроса (демон не отвечает) — отдельно от ошибок команд,
    /// которые раньше стирались следующим успешным ping через 2,5 с.
    @Published var pollError: String?
    private var didLoadOnce = false
    @Published var installRunning = false
    @Published var installOutput = ""
    @Published var selfTestRunning = false
    @Published var selfTest: SelfTestResult?
    /// Состояние щита, при котором получен текущий вердикт, — см. сброс в refresh
    private var lastShieldKey = ""

    let wifi = WiFiMonitor()
    let ui = UIState()
    /// Нужна ли страница установки (демон не найден)
    var needsInstall: Bool {
        if showInstallPage { return true }
        // До первого ответа не показываем «Fortress не установлен»: на старте
        // status.installed ещё false, и приложение уже установлено.
        guard didLoadOnce else { return false }
        return !status.installed && !connected && !installDismissed
    }

    ///владелец-трей (слабая ссылка, чтобы не держать цикл)
    weak var owner: FortressController?
    private let client = FortressClient()
    private var timer: Timer?
    private var cancellable: AnyCancellable?
    private var refreshing = false

    init() {
        cancellable = objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.owner?.modelStateDidChange() }
        }
    }

    var installed: Bool { status.installed }

    func startPolling() {
        timer?.invalidate()
        let t = Timer(timeInterval: 2.5, repeats: true) { _ in
            Task { @MainActor in self.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }

    /// Флаг окна: `states` — самая дорогая команда демона (полный выхлоп

    /// `pfctl -s states`), и пока окно закрыто, он не нужен.
    var windowVisible = false
    private var pollTick = 0

    /// Сокетный I/O уходит с главного потока: иначе зависшее `pfctl` в демоне
    /// подмораживает меню-бар. Флаг занятости ставится и снимается только на
    /// главном акторе — раньше он гонялся между пулами и мог «зависнуть».
    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        pollTick += 1
        let wantStates = windowVisible || pollTick % 4 == 0
        let client = self.client
        Task.detached(priority: .utility) {
            // Демон считается установленным, если его бинарник на месте —
            // сокет появляется только когда демон уже запущен, и не должен
            // маскировать установленный, но пока не отвечающий демон.
            let installed = FileManager.default.fileExists(atPath: FortressClient.daemonPath)
                || FileManager.default.fileExists(atPath: FortressClient.socketPath)
            let s = client.request(["cmd": "status"], timeout: 8)
            let ok = s?["ok"] as? Bool == true && s?["enabled"] is Bool
                && s?["pfEnabled"] is Bool && s?["anchorLoaded"] is Bool
            await MainActor.run {
                self.apply(connected: ok, status: s, installed: installed)
            }
            let st = (ok && wantStates) ? client.request(["cmd": "states"], timeout: 12) : nil
            await MainActor.run {
                self.refreshing = false
                if ok && wantStates {
                    self.statesUnavailable = st?["ok"] as? Bool != true
                    self.statesTotal = (st?["total"] as? Int) ?? 0
                    self.statesSample = (st?["sample"] as? [String]) ?? []
                }
            }
        }
    }

    private func apply(connected ok: Bool, status s: [String: Any]?, installed: Bool) {
        connected = ok
        didLoadOnce = true
        status.installed = installed
        guard ok else {
            // Единственный источник правды — ответ демона. Если статус недоступен,
            // враньё «защита включена», старый зелёный вердикт и счётчики из
            // прошлого ответа опаснее, чем «нет связи»: показываем только это.
            status = FortressStatus(installed: installed)
            selfTest = nil
            lastShieldKey = ""
            statesTotal = 0
            statesSample = []
            statesUnavailable = true
            pollError = "Не удалось получить состояние защиты"
            return
        }
        pollError = nil
        if let s {
            status.enabled = (s["enabled"] as? Bool) ?? false
            status.profile = (s["profile"] as? String) ?? "trusted"
            status.appliedProfile = (s["appliedProfile"] as? String) ?? status.profile
            status.ssid = (s["ssid"] as? String) ?? ""
            status.networkProfiles = (s["networkProfiles"] as? [String: String]) ?? [:]
            status.knownNetworks = (s["knownNetworks"] as? [String]) ?? []
            status.unknownProfile = (s["unknownProfile"] as? String) ?? "strict"
            status.autoUpdate = (s["autoUpdate"] as? Bool) ?? true
            status.lists = (s["lists"] as? [String]) ?? []
            status.blockAds = (s["blockAds"] as? Bool) ?? false
            status.domains = (s["domains"] as? [String]) ?? []
            status.anchorLoaded = (s["anchorLoaded"] as? Bool) ?? false
            status.blockEvaluations = (s["blockEvaluations"] as? Int) ?? 0
            status.pfEnabled = (s["pfEnabled"] as? Bool) ?? false
            status.seedFileExists = (s["seedFileExists"] as? Bool) ?? false
            status.adsCount = (s["adsCount"] as? Int) ?? 0
            status.listDomains = (s["listDomains"] as? Int) ?? 0
            status.totalDomains = (s["totalDomains"] as? Int) ?? 0
            status.adsRefreshFailed = s["adsRefreshFailed"] as? Bool ?? false
            status.listFailures = s["listFailures"] as? Int ?? 0
            status.fetchingLists = s["fetchingLists"] as? Bool ?? false
            status.rebuildingAds = s["rebuildingAds"] as? Bool ?? false
            status.lastListFetchAge = (s["lastListFetchAge"] as? Int) ?? -1
        }
        // Вердикт самодиагностики описывает то состояние, в котором его
        // получали: зелёное «Защита работает» под красной шапкой «защита
        // выключена» — это две правды про один экран. Сбрасываем его при смене
        // любого из трёх признаков работы щита.
        let shieldKey = "\(status.enabled)/\(status.pfEnabled)/\(status.anchorLoaded)"
        if shieldKey != lastShieldKey {
            lastShieldKey = shieldKey
            selfTest = nil
        }
        // Демон мог не получить reportSsid (rate-limit больше его не касается,
        // но сеть могла смениться до ответа) — сверяем и повторяем, пока
        // фактический профиль в ядре не совпадёт с текущей сетью.
        reconcileSSID()
    }

    /// Досылаем SSID, пока демон не подтвердит, что применил именно его.
    private func reconcileSSID() {
        guard connected else { return }
        let name = wifi.currentSSID
        guard !name.isEmpty, name != status.ssid, name != lastReportedSSID else { return }
        reportSsid(name)
    }

    /// Профиль, который реально действует для сети: свой либо базовый.
    func effectiveProfile(for ssid: String) -> String {
        status.networkProfiles[ssid] ?? status.profile
    }

    /// Таймаут больше серверного (120 с): иначе GUI сдаётся раньше, чем демон
    /// отвечает, и показывает «недоступен» для команды, которая ещё выполнится.
    func perform(_ name: String, _ req: [String: Any], completion: (@MainActor (Bool) -> Void)? = nil) {
        busyMessage = name
        lastError = nil
        let client = self.client
        Task.detached(priority: .userInitiated) {
            let resp = client.request(req, timeout: 130)
            await MainActor.run {
                self.busyMessage = nil
                let ok = (resp?["ok"] as? Bool) == true
                if ok {
                    self.refresh()
                } else {
                    self.lastError = (resp?["error"] as? String) ?? "Демон Fortress недоступен"
                }
                completion?(ok)
            }
        }
    }

    func setEnabled(_ on: Bool) {
        let previous = status.enabled
        status.enabled = on   // тумблер не отпрыгивает, пока ждём ответа
        perform(on ? "Включение…" : "Выключение…", ["cmd": on ? "enable" : "disable"]) { ok in
            if !ok { self.status.enabled = previous; self.refresh() }
        }
    }
    func setProfile(_ p: String) { perform("Применение профиля…", ["cmd": "setProfile", "profile": p]) }
    func setNetworkProfile(ssid: String, profile: String?) {
        var req: [String: Any] = ["cmd": "setNetworkProfile", "ssid": ssid]
        req["profile"] = profile ?? NSNull()
        perform("Привязка сети…", req)
    }
    private var lastReportedSSID: String?
    private var ssidReportInFlight = false

    func reportSsid(_ ssid: String) {
        guard !ssidReportInFlight else { return }
        ssidReportInFlight = true
        let client = self.client
        Task.detached(priority: .utility) {
            let resp = client.request(["cmd": "reportSsid", "ssid": ssid], timeout: 15)
            await MainActor.run {
                self.ssidReportInFlight = false
                // Отмечаем доставку только по подтверждению демона: иначе одна
                // потерянная команда оставляла старый профиль навсегда.
                if (resp?["ok"] as? Bool) == true { self.lastReportedSSID = ssid }
            }
        }
    }

    /// Проверка pf-дозора: после пробуждения от сна ссылка на pf могла потеряться.
    func ensurePfNow() {
        let client = self.client
        Task.detached(priority: .utility) {
            _ = client.request(["cmd": "ensurePf"], timeout: 15)
        }
    }

    func runSelfTest(completion: (@MainActor (SelfTestResult?) -> Void)? = nil) {
        guard !selfTestRunning else { return }
        selfTestRunning = true
        lastError = nil
        let client = self.client
        Task.detached(priority: .userInitiated) {
            let resp = client.request(["cmd": "selftest"], timeout: 100)
            await MainActor.run {
                self.selfTestRunning = false
                let r = (resp.flatMap { SelfTestResult($0) })
                if let r { self.selfTest = r } else {
                    self.lastError = (resp?["error"] as? String) ?? "Демон Fortress недоступен"
                }
                completion?(r)
                self.refresh()
            }
        }
    }
    func setAutoUpdate(_ on: Bool) {
        let previous = status.autoUpdate
        status.autoUpdate = on
        perform("Сохранение…", ["cmd": "setAutoUpdate", "autoUpdate": on]) { ok in
            if !ok { self.status.autoUpdate = previous }
        }
    }
    func setUnknownProfile(_ p: String) {
        let previous = status.unknownProfile
        status.unknownProfile = p
        perform("Сохранение…", ["cmd": "setUnknownProfile", "profile": p]) { ok in
            if !ok { self.status.unknownProfile = previous }
        }
    }
    func forgetNetwork(_ ssid: String) { perform("Отвязка сети…", ["cmd": "forgetNetwork", "ssid": ssid]) }
    func trustNetwork(_ ssid: String) { perform("Сети доверено…", ["cmd": "trustNetwork", "ssid": ssid]) }
    func setLists(_ urls: [String], completion: (@MainActor (Bool) -> Void)? = nil) {
        perform("Сохранение списков…", ["cmd": "setLists", "lists": urls], completion: completion)
    }
    func setBlockAds(_ on: Bool) {
        let previous = status.blockAds
        status.blockAds = on
        perform(on ? "Включение блокировки рекламы…" : "Выключение…",
                ["cmd": "setBlockAds", "blockAds": on]) { ok in
            if !ok { self.status.blockAds = previous }
        }
    }
    func addDomains(_ list: [String]) { perform("Добавление…", ["cmd": "blacklist", "action": "add", "domains": list]) }
    func removeDomain(_ d: String) { perform("Удаление…", ["cmd": "blacklist", "action": "remove", "domain": d]) }
    func refreshAds() { perform("Обновление списков…", ["cmd": "blacklist", "action": "refresh"]) }
}
