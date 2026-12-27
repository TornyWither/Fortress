import Foundation

final class Engine {
    static let shared = Engine()
    let queue = DispatchQueue(label: "fortress.engine")
    /// Позволяет отличить «мы уже внутри очереди движка» от внешнего вызова —
    /// иначе `queue.sync` из её же нечётного потока устроил бы себе дедлок.
    static let queueKey: DispatchSpecificKey<Bool> = {
        let k = DispatchSpecificKey<Bool>()
        shared.queue.setSpecific(key: k, value: true)
        return k
    }()
    private(set) var config = Config.load()

    /// Снимок конфига для кода вне очереди движка (списки, сокетный сервер).
    /// Читать `config` напрямую из другого потока нельзя: структура мутируется
    /// в очереди, и копия могла получиться «порванной».
    func configSnapshot() -> Config { sync { config } }

    // Маркер для встроенного списка рекламы в user-domains
    static let seedMarker = "_"

    var lastListDomains: [String] = []
    var lastListDomainsCount = 0
    private var lastListFetch = Date.distantPast
    /// Кэш seed-файла и объединённого списка доменов: статус запрашивают каждые
    /// 2.5 с, а чтение файла и `Set` из десятков тысяч имён на каждый опрос —
    /// лишняя работа в единственной очереди движка.
    private var seedCache: [String]?
    private var effectiveCache: [String]?

    /// Все изменения состояния демона идут через эту очередь. Раньше каждый
    /// запрос выполнялся в произвольном потоке глобального пула и два потока
    /// правили один и тот же `config` (структура по значениям): переключатель
    /// защиты и отчёт SSID могли перезатереть друг друга, а `apply()` —
    /// перезагрузить правила дважды параллельно. Теперь `config` трогает
    /// только один поток.
    @discardableResult
    func sync<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: Engine.queueKey) != nil {
            return try work()      // уже внутри очереди — не блокируем её повторно
        }
        return try queue.sync(execute: work)
    }

    func async(_ work: @escaping () -> Void) {
        queue.async { work() }
    }

    /// Любая запись состояния сбрасывает кэш статуса: иначе интерфейс после
    /// нажатия тумблера показал бы старые данные.
    @discardableResult
    func mutate<T>(_ work: () throws -> T) rethrows -> T {
        try sync {
            // Сброс кэшей — внутри очереди: снаружи это была гонка с
            // `statusJSONCached`, который читает `cachedStatus` здесь же.
            defer { invalidateCachesLocked() }
            return try work()
        }
    }

    /// Вызывать только в очереди движка.
    private func invalidateCachesLocked() {
        cachedStatus = nil
        cachedStatusAt = Date.distantPast
        effectiveCache = nil
        seedCache = nil
    }

    /// Кэш ответа `status`: GUI опрашивает демон каждые 2.5 секунды, а статус
    /// поднимает по два-три процесса pfctl. За 1.5 секунды ничего не успевает
    /// измениться, а любая команда сама сбрасывает кэш.
    private var cachedStatus: [String: Any]?
    private var cachedStatusAt = Date.distantPast
    static let statusCacheTTL: TimeInterval = 1.5

    /// Статус читается в очереди движка: все тяжёлые шаги (резолв списков)
    /// из неё вынесены, поэтому очередь занята только короткими pfctl —
    /// запрос статуса от GUI ждёт их, а не висит до таймаута.
    func statusJSONCached() -> [String: Any] {
        sync {
            if let c = cachedStatus, Date().timeIntervalSince(cachedStatusAt) < Self.statusCacheTTL {
                return c
            }
            let fresh = statusJSON()
            cachedStatus = fresh
            cachedStatusAt = Date()
            return fresh
        }
    }

    /// Единственный «тяжёлый» выхлоп pf для статуса: `-a ANCHOR -s rules -v`
    /// печатает и сами правила, и их счётчики, и (в родительском якоре)
    /// монтирующую строку. Раньше статус дергал `-s rules` трижды.
    private struct PfSnapshot {
        var blockEvaluations = 0
        var fortressRules = false
        var mountLoaded = false
        var pfEnabled = false
    }

    private func pfSnapshot() -> PfSnapshot {
        var s = PfSnapshot()
        s.mountLoaded = Pfctl.hasMountRule(Pfctl.output(["-a", SUBANCHOR, "-s", "rules"]),
                                           leaf: ANCHOR_LEAF)
        let dump = Pfctl.output(["-a", ANCHOR, "-s", "rules", "-v"])
        s.blockEvaluations = SelfTest.parseCounters(dump).evaluations
        s.fortressRules = Pfctl.hasRules(text: dump)
        // Третий (и последний) процесс на снимок: раньше `pfEnabled` считался
        // в обход кэша на каждый запрос статуса — то есть каждые 2.5 с.
        s.pfEnabled = Pfctl.isEnabled()
        return s
    }

    /// Адреса блокировки. pf привязывает список `{ ... }` к правилу в момент
    /// загрузки, поэтому список лежит в тексте правил якоря, а не в отдельной
    /// таблице: объявленную в якоре таблицу его же правила не видят.
    private(set) var adsAddresses: [String] = []

    private var adsRefreshFailed = false
    private var listFailures = 0
    private var appliedSources: [String] = []

    func applyListDomains(_ list: [String], sources: [String], failures: Int) {
        queue.async {
            guard sources == self.config.lists else { return }
            self.listFailures = failures
            self.cachedStatus = nil
            if failures == 0 && !sources.isEmpty { self.lastListFetch = Date() }
            // При полном отказе сохраняем и уже загруженные в pf адреса.
            if failures > 0 && failures == Set(sources).count && self.appliedSources == sources { return }
            if failures > 0 && list.isEmpty && self.appliedSources.isEmpty { return }
            self.appliedSources = sources
            self.lastListDomains = list
            self.lastListDomainsCount = list.count
            self.invalidateCachesLocked()
            if self.isBlockingActive() {
                self.rebuildAds()
            }
        }
    }

    /// Порядок важен: резолвится только первые MAX_BLOCK_DOMAINS, поэтому
    /// сначала идут свои домены пользователя (он их выбрал сам), затем seed,
    /// затем внешние списки — уже отсортированные по числу списков, где
    /// встретился домен (см. ListsScheduler). Раньше `Set(...).sorted()`
    /// перемешивал всё по алфавиту, и в резолв попадали случайные имена.
    func effectiveDomains() -> [String] {
        if let cached = effectiveCache { return cached }
        var seen = Set<String>()
        var merged: [String] = []
        let groups = [userDomains(), seedDomains(), lastListDomains]
        merged.reserveCapacity(groups.reduce(0) { $0 + $1.count })
        for group in groups {
            for d in group where seen.insert(d).inserted { merged.append(d) }
        }
        effectiveCache = merged
        return merged
    }

    /// Списки по умолчанию при первом запуске — проверенные curated-списки,
    /// их обновляют авторы; демон подтягивает новые адреса сам.
    /// Параметры pgl — через `&`: валидатор URL отбрасывает `;`, и список с
    /// «`;`» в строке молча не сохранялся.
    /// Семь списков от ведущих adblock-проектов: разные школы фильтрации
    /// перекрывают разные классы мусора, а совпадения по нескольким спискам
    /// дают приоритет при резолве (см. ListsScheduler).
    static let previousLists: [String] = [
        // HaGeZi Multi PRO — лучший «широкий» список: реклама, трекеры,
        // метрики, телеметрия, фишинг, майнинг. Формат: только домены.
        "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/pro-onlydomains.txt",
        // OISD big — независимый курируемый список с минимальным числом
        // ложных срабатываний (не блокирует «полезные» CDN).
        "https://raw.githubusercontent.com/sjhgvr/oisd/main/domainswild_big.txt",
        // AdGuard DNS filter — эталонный набор от разработчиков AdGuard.
        "https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt",
        // 1Hosts Lite — очень полный, при этом «lite» без перегибов.
        "https://raw.githubusercontent.com/badmojr/1Hosts/master/Lite/hosts.txt",
        // StevenBlack — классический объединённый hosts (реклама + малварь).
        "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts",
        // AdAway и Peter Lowe — компактные, но давно проверенные.
        "https://adaway.org/hosts.txt",
        "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=0&mimetype=plaintext",
    ]

    // Сборки uAssetsCDN уже включают годовые разделы и resource-abuse.
    static let uBlockLists = ["filters", "privacy", "badware"].map {
        "https://raw.githubusercontent.com/uBlockOrigin/uAssetsCDN/main/filters/\($0).min.txt"
    }
    static let browserLists = uBlockLists + [
        "https://ublockorigin.github.io/uAssets/thirdparties/easylist.txt",
        "https://ublockorigin.github.io/uAssets/thirdparties/easyprivacy.txt"
    ]
    static let defaultLists = previousLists + browserLists

    /// Набор списков прошлых версий. Если пользователь их не менял, при
    /// обновлении подменяем на актуальный набор — иначе новые списки
    /// достались бы только чистой установке.
    static let legacyDefaultLists: [String] = [
        "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts",
        "https://adaway.org/hosts.txt",
        "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=0&mimetype=plaintext",
    ]

    func ensureDefaultLists() {
        if Set(config.lists) == Set(Self.previousLists) || Set(config.lists) == Set(Self.legacyDefaultLists) {
            logf("списки по умолчанию обновлены до набора 1.5")
            config.lists = Self.defaultLists
            config.save()
            return
        }
        if config.lists.isEmpty {
            config.lists = Self.defaultLists
            config.save()
        }
    }

    func statusJSON() -> [String: Any] {
        let pf = pfSnapshot()
        return [
            "ok": true,
            "enabled": config.enabled,
            "profile": config.baseProfile,
            "appliedProfile": config.appliedProfile,
            "ssid": config.lastSSID,
            "networkProfiles": config.networkProfiles,
            "knownNetworks": config.knownNetworks,
            "unknownProfile": config.unknownProfile,
            "autoUpdate": config.autoUpdate,
            "lists": config.lists,
            "blockAds": config.blockAds,
            "domains": userDomains(),
            "seedFileExists": FileManager.default.fileExists(atPath: AD_DOMAINS_SEED),
            "anchorLoaded": pf.fortressRules,
            "blockEvaluations": pf.blockEvaluations,
            "adsCount": adsAddresses.count,
            "mountLoaded": pf.mountLoaded,
            "pfEnabled": pf.pfEnabled,
            "holdsRef": config.holdsRef,
            "listDomains": lastListDomainsCount,
            "adsRefreshFailed": adsRefreshFailed,
            "listFailures": listFailures,
            "fetchingLists": ListsScheduler.shared.fetching,
            "rebuildingAds": rebuildingAds,
            "totalDomains": effectiveDomains().count,
            // -1 означает «никогда не загружались»: distantPast дал бы GUI
            // возраст в два миллиарда секунд и надпись «обновлены N ч назад».
            "lastListFetchAge": lastListFetch.timeIntervalSince1970 < 0 ? -1
                : Int(Date().timeIntervalSince(lastListFetch)),
        ]
    }

    func userDomains() -> [String] {
        config.domains.filter { $0 != Self.seedMarker && !$0.hasPrefix("_:") }
    }

    func seedDomains() -> [String] {
        if let cached = seedCache { return cached }
        guard config.domains.contains(Self.seedMarker),
              let txt = try? String(contentsOfFile: AD_DOMAINS_SEED, encoding: .utf8) else {
            seedCache = []
            return []
        }
        let parsed = txt.split(separator: "\n").map { String($0).trimmed.lowercased() }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        seedCache = parsed
        return parsed
    }

    func enable() throws {
        try mutate {
            let before = config.enabled
            config.enabled = true
            do {
                // Правила должны лечь в ядро до того, как pf станет «включён».
                // Иначе при ошибке apply() мы оставили бы config.enabled == true
                // без фильтра — интерфейс показал бы замок, которого нет.
                if adsAddresses.isEmpty && isBlockingActive() { restoreAdsFileLocked() }
                try applyLocked()
            } catch {
                config.enabled = before
                config.save()
                throw error
            }
            config.save()
        }
        // Список адресов не должен задерживать включение: резолв доменов
        // занимает минуты, а защита от входящих нужна сразу.
        rebuildAds()
        // Внешние списки качаем при включении, а не каждые 6 часов вхолостую:
        // пока защита выключена, демон не должен ходить по чужим URL.
        let snap = configSnapshot()
        if snap.autoUpdate && !snap.lists.isEmpty {
            ListsScheduler.shared.fetchNow()
        }
    }

    func disable() throws {
        mutate {
            config.enabled = false
            // Гасим только свой дочерний якорь; монтирующую строку в
            // com.apple/firewall оставляем — она наша, и удалять её здесь незачем.
            // Ошибка очистки не должна мешать сохранить «выключено»: иначе на
            // диске осталось бы enabled=true и демон после рестарта включился бы сам.
            if Pfctl.hasRules(anchor: ANCHOR) {
                do { try Pfctl.flushRules(anchor: ANCHOR) }
                catch { logf("не удалось снять правила якоря: \(error)") }
            }
            // Список адресов живёт в правиле как автоматическая таблица, и `-F rules`
            // её не снимает — лежали бы сиротские таблицы (и persist-таблица fort_ads
            // из прежних сборок заодно).
            Pfctl.killTables(anchor: ANCHOR)
            // Свою ссылку снимаем всегда, когда она есть. Раньше условие было
            // перевёрнуто: при holdsRef=true ссылка оставалась (вопреки README),
            // а при false вызывался `pfctl -d`, гасивший pf всем.
            if config.holdsRef || !(config.pfToken ?? "").isEmpty {
                releasePfHold()
            }
            config.save()
        }
    }

    /// Снимаем свою ссылку на pf через -X. Если токена нет (след прошлой версии),
    /// pf не выключаем: `pfctl -d` погасил бы фильтрацию всем.
    private func releasePfHold() {
        defer {
            config.holdsRef = false
            config.pfToken = nil
        }
        guard let token = config.pfToken, !token.isEmpty else {
            // Без токена снять именно свою ссылку нечем, а `pfctl -d` выключил бы
            // фильтрацию всем. Оставляем pf как есть и честно пишем в журнал.
            logf("pf: токен ссылки отсутствует — pf не выключаю, чтобы не задеть чужие правила")
            return
        }
        do { try Pfctl.release(token: token) }
        catch { logf("pf: не удалось снять ссылку -X \(token): \(error)") }
    }

    func setProfile(_ p: String) throws {
        try mutate {
            guard ["trusted", "standard", "strict"].contains(p) else {
                throw err("неизвестный профиль: \(p)")
            }
            config.baseProfile = p
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    func setNetworkProfile(ssid: String, profile: String?) throws {
        try mutate {
            guard !ssid.isEmpty else { throw err("пустое имя сети") }
            guard profile == nil || ["trusted", "standard", "strict"].contains(profile!) else {
                throw err("неизвестный профиль: \(profile!)")
            }
            if let profile {
                config.networkProfiles[ssid] = profile
                if !config.knownNetworks.contains(ssid) { config.knownNetworks.append(ssid) }
            } else {
                // «базовый профиль» в интерфейсе означает «никакого собственного»,
                // иначе привязка навсегда переживет смену базового профиля.
                config.networkProfiles.removeValue(forKey: ssid)
            }
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    /// GUI сообщает имя сети: SSID Wi-Fi, псевдоним проводной сети или пустую строку.
    func reportSsid(_ ssid: String) throws {
        try mutate {
            guard ssid.count <= 64 else { return }
            guard ssid != config.lastSSID else { return }
            let before = config.appliedProfile
            config.lastSSID = ssid
            if config.enabled { try applyLocked() }
            config.save()
            logf("сеть: \(ssid.isEmpty ? "без связи" : ssid), профиль \(config.appliedProfile)"
                + (before == config.appliedProfile ? "" : " (был \(before))"))
        }
    }

    func forgetNetwork(_ ssid: String) throws {
        try mutate {
            config.knownNetworks.removeAll { $0 == ssid }
            config.networkProfiles.removeValue(forKey: ssid)
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    func trustNetwork(_ ssid: String, profile: String? = nil) throws {
        try mutate {
            guard !ssid.isEmpty else { throw err("пустое имя сети") }
            if let p = profile, !["trusted", "standard", "strict"].contains(p) {
                throw err("неизвестный профиль: \(p)")
            }
            if !config.knownNetworks.contains(ssid) { config.knownNetworks.append(ssid) }
            if let profile { config.networkProfiles[ssid] = profile }
            if config.enabled { try applyLocked() }
            config.save()
            logf("сеть «\(ssid)» доверена, профиль \(config.networkProfiles[ssid] ?? config.baseProfile)")
        }
    }

    func setUnknownProfile(_ p: String) throws {
        try mutate {
            guard ["trusted", "standard", "strict"].contains(p) else {
                throw err("неизвестный профиль: \(p)")
            }
            config.unknownProfile = p
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    func setAutoUpdate(_ on: Bool) throws {
        mutate {
            config.autoUpdate = on
            config.save()
        }
        if on { ListsScheduler.shared.scheduleIfNeeded() }
    }

    /// Потолок числа списков: демон ходит в них curl'ом от root. Без ограни
    /// одна опечатка (или злой человек с доступом к сокету) превращает
    /// «обновление списков» в бесконечную загрузку чужих сайтов.
    static let maxLists = 32

    func setLists(_ urls: [String]) throws {
        try mutate {
            let cleaned = urls.map { $0.trimmed }
                .filter { $0.hasPrefix("https://") || $0.hasPrefix("http://") }
            guard cleaned.count <= Self.maxLists else {
                throw err("слишком много списков: максимум \(Self.maxLists)")
            }
            if config.lists != cleaned {
                lastListFetch = .distantPast
                listFailures = 0
            }
            config.lists = cleaned
            config.save()
        }
        ListsScheduler.shared.fetchNow()
    }

    func setBlockAds(_ on: Bool) throws {
        try mutate {
            if on {
                if !config.domains.contains(Self.seedMarker) { config.domains.append(Self.seedMarker) }
            } else {
                config.domains.removeAll { $0 == Self.seedMarker }
            }
            config.blockAds = on
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    /// Один список доменов тоже должен быть ограничен: он уходит и в pf-правила,
    /// и в резолвер.
    static let maxUserDomains = 2000

    func addDomains(_ list: [String]) throws {
        try mutate {
            let cleaned = list.map { $0.trimmed.lowercased() }.filter { isValidDomain($0) }
            guard !cleaned.isEmpty else { throw err("некорректные домены") }
            let merged = Set(config.domains).union(cleaned).count
            guard merged <= Self.maxUserDomains else {
                throw err("слишком большой собственный список: максимум \(Self.maxUserDomains) доменов")
            }
            for d in cleaned where !config.domains.contains(d) { config.domains.append(d) }
            config.domains.sort()
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    func removeDomain(_ d: String) throws {
        try mutate {
            config.domains.removeAll { $0 == d.trimmed.lowercased() }
            if config.enabled { try applyLocked() }
            config.save()
        }
    }

    /// Пересобрать адреса блокировки (seed + пользовательские + внешние списки)
    /// и перезагрузить правила: список адресов живёт внутри правил, а не в таблице.
    ///
    /// Резолв тысяч доменов и загрузка правил занимают минуты. Раньше этот вызов
    /// шел прямо из главного цикла демона (таймер на 6 часов) и из пула потоков,
    /// где уже лежал сокетный запрос, — демон молчал, а GUI показывал «демон не
    /// отвечает». Теперь работа уходит в отдельный поток, а очередь движка
    /// остаётся свободной.
    private var rebuildingAds = false

    /// Единственная точка входа для пересборки. Проверка флага и запуск
    /// делаются внутри очереди движка, а не синхронным вызовом: иначе поток
    /// резолвера мог бы ждать очередь, которая в этот момент ждёт его же.
    func rebuildAds() {
        async {
            guard !self.rebuildingAds else { return }
            self.rebuildingAds = true
            let domains = self.effectiveDomains()
            DispatchQueue.global(qos: .utility).async {
                let addrs: [String]?
                do {
                    addrs = try self.resolveAdsBlocking(domains)
                } catch {
                    logf("ads refresh failed: \(error)")
                    addrs = nil
                }
                self.async {
                    self.rebuildingAds = false
                    self.cachedStatus = nil
                    guard domains == self.effectiveDomains() else {
                        self.rebuildAds()
                        return
                    }
                    self.adsRefreshFailed = true
                    guard let addrs else { return }
                    let previous = self.adsAddresses
                    do {
                        self.adsAddresses = addrs
                        if self.config.enabled { try self.applyLocked() }
                        self.saveAdsFile(addrs)
                        self.adsRefreshFailed = false
                        logf("список блокировки применён: \(addrs.count) адресов")
                    } catch {
                        self.adsAddresses = previous
                        if self.config.enabled {
                            do { try self.applyLocked() }
                            catch { logf("ads rollback failed: \(error)") }
                        }
                        logf("ads refresh failed: \(error)")
                    }
                }
            }
        }
    }

    /// Тяжёлая часть: резолв и фильтрация. Вызывается вне очереди движка
    /// и ничего в ней не меняет — домены приходят снимком.
    private func resolveAdsBlocking(_ all: [String]) throws -> [String] {
        let capped = all.count > MAX_BLOCK_DOMAINS ? Array(all.prefix(MAX_BLOCK_DOMAINS)) : all
        logf("сборка адресов блокировки: \(capped.count) доменов из \(all.count)")
        let (map, cacheHits) = cachedResolveMap(capped)
        logf("резолв: \(cacheHits) доменов взято из кэша, \(capped.count - cacheHits) разрешено заново")
        guard capped.isEmpty || !map.isEmpty else {
            throw err("DNS не вернул адресов, сохранена предыдущая блокировка")
        }
        var resolved = Set<String>()
        for ips in map.values { resolved.formUnion(ips) }
        let allow = InfraAllowlist.addresses().union(InfraAllowlist.sharedIPs(map))
        let addrs = InfraAllowlist.filter(Array(resolved), allow: allow).sorted()
        logf("список блокировки собран: \(capped.count) доменов -> \(addrs.count) адресов"
            + " (убрано инфраструктурных и общих: \(resolved.count - addrs.count))")
        return addrs
    }

    /// Сколько живёт запись кэша резолва. Списки обновляются раз в 6 часов,
    /// а адреса CDN меняются реже — 12 часов дают заметную экономию DNS-трафика
    /// и не приводят к блокировке по устаревшему адресу.
    private static let resolveCacheTTL: TimeInterval = 12 * 3600

    private func loadResolveCache() -> [String: (ips: [String], at: Date)] {
        var cache: [String: (ips: [String], at: Date)] = [:]
        guard let txt = try? String(contentsOfFile: ADS_CACHE_FILE, encoding: .utf8) else { return cache }
        for line in txt.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3, let ts = Double(parts[2]), ts.isFinite, ts >= 0, ts <= Date().timeIntervalSince1970 else { continue }
            let ips = parts[1].split(separator: ",").map(String.init)
                .filter { SelfTest.isIPAddress($0) }
            cache[String(parts[0])] = (ips, Date(timeIntervalSince1970: ts))
        }
        return cache
    }

    private func saveResolveCache(_ cache: [String: (ips: [String], at: Date)]) {
        var lines: [String] = []
        lines.reserveCapacity(cache.count)
        for (domain, entry) in cache {
            lines.append("\(domain)\t\(entry.ips.joined(separator: ","))"
                + "\t\(Int(entry.at.timeIntervalSince1970))")
        }
        try? lines.joined(separator: "\n")
            .write(toFile: ADS_CACHE_FILE, atomically: true, encoding: .utf8)
    }

    /// Резолв с переиспользованием свежих ответов. Параллельность ограничена
    /// 32: слишком много одновременных запросов валит домашние резолверы и
    /// создаёт тот самый трафик, который мы экономиим.
    private func cachedResolveMap(_ domains: [String]) -> (map: [String: [String]], hits: Int) {
        let cache = loadResolveCache()
        let now = Date()
        var fresh: [String: (ips: [String], at: Date)] = [:]
        var stale: [String] = []
        for d in domains {
            if let e = cache[d], !e.ips.isEmpty,
               now.timeIntervalSince(e.at) < Self.resolveCacheTTL {
                fresh[d] = e
            } else {
                stale.append(d)
            }
        }
        if !stale.isEmpty {
            let concurrency = max(8, min(32, stale.count / 64))
            let resolved = Resolver.resolveMap(stale, concurrency: concurrency)
            for (d, ips) in resolved where !ips.isEmpty {
                fresh[d] = (ips, now)
            }
        }
        if stale.count > 0 && !fresh.isEmpty { saveResolveCache(fresh) }
        var map: [String: [String]] = [:]
        map.reserveCapacity(fresh.count)
        for (d, e) in fresh { map[d] = e.ips }
        return (map, domains.count - stale.count)
    }

    /// Сохраняем собранный список: при следующем старте демона правила получают
    /// адреса сразу, не дожидаясь резолва. Пустой файл — тоже состояние.
    private func saveAdsFile(_ addrs: [String]) {
        try? addrs.joined(separator: "\n").write(toFile: ADS_ADDRS_FILE, atomically: true, encoding: .utf8)
    }

    /// Последний собранный список адресов с диска. Вызывается только внутри
    /// очереди движка — наружу его обёртки не имеет.
    private func restoreAdsFileLocked() {
        guard let txt = try? String(contentsOfFile: ADS_ADDRS_FILE, encoding: .utf8) else { return }
        adsAddresses = txt.split(separator: "\n").map { String($0).trimmed }
            .filter { SelfTest.isIPAddress($0) }
    }

    /// «Включил и забыл»: старт демона после перезагрузки. Адреса берём из
    /// последнего сохранённого списка, чтобы блокировка началась сразу, не
    /// дожидаясь резолва.
    func applyNow() throws {
        try mutate {
            if adsAddresses.isEmpty { restoreAdsFileLocked() }
            try applyLocked()
        }
    }

    /// Снимок для самодиагностики: читается один раз, дальше проверка живёт
    /// вне очереди движка и никаких полей не касается.
    struct StateSnapshot {
        var enabled = false
        var blockingActive = false
        var wantsAds = 0
        var userDomainCount = 0
    }

    func stateSnapshot() -> StateSnapshot {
        sync {
            StateSnapshot(enabled: config.enabled,
                          blockingActive: isBlockingActive(),
                          wantsAds: adsAddresses.count,
                          userDomainCount: userDomains().count)
        }
    }

    /// Дозор: правила в якоре ничего не фильтруют, пока pf выключен,
    /// а выключить его может что угодно извне.
    func ensurePf() {
        queue.async {
            guard self.config.enabled else { return }
            let holdsPf = !(self.config.pfToken ?? "").isEmpty
            let alive = Pfctl.isEnabled()
            // Проверяем не только «pf включён», но и что наши правила всё ещё
            // в якоре: иначе watchdog молчал бы после чужого `pfctl -a … -F`.
            let rulesPresent = Pfctl.hasRules(anchor: ANCHOR)
                && Pfctl.hasMountRule(Pfctl.output(["-a", SUBANCHOR, "-s", "rules"]),
                                      leaf: ANCHOR_LEAF)
            if alive && holdsPf && rulesPresent { return }
            do {
                try self.applyLocked()
                if !alive { logf("pf был выключен извне — включили и переустановили правила") }
            } catch {
                logf("дозор pf: \(error)")
            }
        }
    }

    /// Фильтрация по адресам нужна, когда пользователь её сам включил: блокировка
    /// рекламы (seed + внешние списки) или хотя бы один свой домен. Сами по себе
    /// списки — только источник адресов, а не запрос блокировать.
    func isBlockingActive() -> Bool {
        config.blockAds || !userDomains().isEmpty
    }

    private func applyLocked() throws {
        guard config.enabled else { return }
        try ensureMountRule()
        let adActive = isBlockingActive()
        let allow = InfraAllowlist.localInfrastructure()
        let text = Rules.anchorRules(profile: config.appliedProfile,
                                     adActive: adActive,
                                     addresses: adsAddresses,
                                     allow: allow)
        do {
            // Обычная перезагрузка списка адресов проходит сразу: pf меняет
            // правила своего якоря атомарно, и беззащитного окна нет.
            let started = Date()
            try Pfctl.loadRules(anchor: ANCHOR, text: text)
            logf("правила загружены за \(String(format: "%.1f", Date().timeIntervalSince(started))) с "
                + "(\(adsAddresses.count) адресов, \(text.utf8.count) байт)")
            try verifyAnchorRules(adActive: adActive, addresses: adsAddresses, allow: allow)
        } catch {
            // Таймаут или ошибка проверки не повод снимать действующие правила.
            guard (error as NSError).domain == "pfctl",
                  error.localizedDescription.localizedCaseInsensitiveContains("Resource busy") else { throw error }
            // Ядро не отдаёт место под новые таблицы, пока привязаны таблицы
            // прошлого ruleset («Resource busy» — так встречает сборка с
            // table <fort_ads>). Чистим только свой конечный якорь: чужие
            // правила (Application Firewall, AirDrop) не трогаем.
            logf("перезагрузка правил с первого раза не прошла — снимаю таблицы якоря: "
                + error.localizedDescription.prefix(160))
            try? Pfctl.flushRules(anchor: ANCHOR)
            Pfctl.killTables(anchor: ANCHOR)
            try Pfctl.loadRules(anchor: ANCHOR, text: text)
            try verifyAnchorRules(adActive: adActive, addresses: adsAddresses, allow: allow)
        }
        let holdsPf = !(config.pfToken ?? "").isEmpty
        if !holdsPf || !Pfctl.isEnabled() {
            config.pfToken = try Pfctl.enableAndHold()
            config.holdsRef = true
        }
        config.save()
    }

    /// Монтирующая строка в родительском якоре. Якорь `com.apple/firewall` создаёт
    /// сам Fortress (системные — `com.apple/200.AirDrop` и
    /// `com.apple/250.ApplicationFirewall`), но загружать в него правила «поверх»
    /// всё равно нельзя: `pfctl -f` заменяет ruleset целиком, и чужие строки,
    /// если они там окажутся, будут стёрты. Поэтому чужие top-level правила —
    /// ошибка, а не повод перезаписать.
    private func ensureMountRule() throws {
        let parent = Pfctl.output(["-a", SUBANCHOR, "-s", "rules"])
        if Pfctl.hasMountRule(parent, leaf: ANCHOR_LEAF) { return }
        let foreign = Pfctl.topLevelLines(parent).filter { $0 != "anchor \"\(ANCHOR_LEAF)\"" }
        guard foreign.isEmpty else {
            throw err("якорь \(SUBANCHOR) содержит чужие правила — не перезаписываю: "
                + foreign.prefix(2).joined(separator: " / "))
        }
        try Pfctl.loadRules(anchor: SUBANCHOR, text: Rules.mountRule)
    }

    /// После загрузки правил в ядро сверяемся с выводом pfctl: якорь обязан
    /// содержать точечное правило «запретить всё» и разрешающее исходящее.
    /// Если чего-то нет — ядро не приняло ruleset (или принял не полностью),
    /// и мы сообщаем об ошибке, чтобы enable() откатил config.enabled.
    ///
    /// На macOS 27 pf выносит списки адресов в автоматические таблицы
    /// (<__automatic_...>), поэтому ищем ссылку на таблицу, а не inline-список.
    private func verifyAnchorRules(adActive: Bool, addresses: [String], allow: [String]) throws {
        let dump = Pfctl.output(["-a", ANCHOR, "-s", "rules"])
        guard !dump.isEmpty else {
            throw err("якорь пуст после загрузки правил")
        }
        // Сверяем смысл правила, а не точное форматирование: pfctl в разных
        // версиях macOS печатает `flags S/SA keep state` по-разному, и жёсткое
        // сравнение строк превращало успешную загрузку в «защита не включилась».
        guard dump.contains("block drop in quick") else {
            throw err("в ядре нет точечного правила блокировки входящих")
        }
        guard dump.contains("pass out quick") else {
            throw err("в ядре нет правила исходящих соединений")
        }
        // Инфраструктурные правила (DNS, шлюз, публичные резолверы) должны быть в правилах
        // перед блоком, иначе защита отрежет сеть.
        for ip in allow {
            guard dump.contains("pass out quick") && dump.contains(ip) else {
                logf("предупреждение: инфраструктурный адрес \(ip) не найден в правилах")
                break
            }
        }
        if adActive {
            // macOS 27+: адреса в автоматической таблице, старых версиях — inline.
            let hasBlockRule = dump.contains("block drop out quick log inet to {")
                || dump.contains("block drop out quick log inet6 to {")
                || dump.contains("to <__automatic_")
                || dump.contains("from <__automatic_")
            guard hasBlockRule else {
                throw err("в ядре нет правил блокировки по списку адресов")
            }
            if !addresses.isEmpty {
                // Проверяем, что автоматическая таблица с адресами существует.
                let tables = Pfctl.output(["-a", ANCHOR, "-s", "Tables"])
                guard !tables.isEmpty else {
                    throw err("адреса блокировки не попали в ядро (таблица пуста)")
                }
            }
        }
    }
}

func isValidDomain(_ s: String) -> Bool {
    guard s.count >= 3, s.count <= 253 else { return false }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
    return s.rangeOfCharacter(from: allowed.inverted) == nil && s.contains(".")
        && !s.hasPrefix(".") && !s.hasSuffix(".")
}

func err(_ m: String) -> NSError {
    NSError(domain: "fortress", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
}
