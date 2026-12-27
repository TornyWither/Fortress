import Foundation

// Логические тесты Fortress: компилируются вместе с исходниками демона (см. test.sh),
// поэтому видят внутренние типы без публичных обёрток. Файлов и pf здесь не трогаем.

var failures = 0
var checks = 0

func expect(_ condition: Bool, _ what: String) {
    checks += 1
    if !condition {
        failures += 1
        print("  ПРОВАЛ: \(what)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ what: String) {
    expect(actual == expected, "\(what): получено \(actual), ожидалось \(expected)")
}

func decodeConfig(_ json: String) -> Config? {
    guard let d = json.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(Config.self, from: d)
}

// MARK: - Конфиг: старые файлы обязаны распаковываться целиком

print("Config: совместимость со старыми версиями")
let old = """
{
  "enabled": true,
  "baseProfile": "standard",
  "blockAds": true,
  "domains": ["example.com", "_"],
  "holdsRef": true,
  "autoUpdate": false,
  "lists": ["https://adaway.org/hosts.txt"],
  "networkProfiles": {"fh_home": "trusted"},
  "knownNetworks": ["fh_home", "cafe"],
  "unknownProfile": "strict",
  "lastSSID": "fh_home"
}
"""
if let c = decodeConfig(old) {
    expect(c.enabled, "enabled сохранён")
    expectEqual(c.baseProfile, "standard", "baseProfile сохранён")
    expect(c.blockAds, "blockAds сохранён")
    expectEqual(c.domains, ["example.com", "_"], "domains сохранены")
    expect(c.holdsRef, "holdsRef сохранён (иначе pf не снимется)")
    expect(!c.autoUpdate, "autoUpdate сохранён")
    expectEqual(c.lists, ["https://adaway.org/hosts.txt"], "lists сохранены")
    expectEqual(c.networkProfiles, ["fh_home": "trusted"], "привязки сетей сохранены")
    expectEqual(c.knownNetworks, ["fh_home", "cafe"], "доверенные сети сохранены")
    expectEqual(c.unknownProfile, "strict", "unknownProfile сохранён")
    expectEqual(c.lastSSID, "fh_home", "lastSSID сохранён")
    expectEqual(c.appliedProfile, "trusted", "своя привязка важнее доверия")
} else {
    expect(false, "конфиг без pfToken должен распаковываться")
}

if let c = decodeConfig("{}") {
    expectEqual(c.baseProfile, "trusted", "пустой конфиг -> дефолты")
    expect(!c.enabled, "пустой конфиг -> защита выключена")
    expectEqual(c.unknownProfile, "strict", "незнакомые сети по умолчанию строги")
} else {
    expect(false, "пустой JSON должен распаковываться")
}

expect(decodeConfig("не json") == nil, "битый JSON не должен давить в дефолты молча")

// Новый полем меньше/больше — round-trip текущего формата
var full = Config()
full.enabled = true
full.baseProfile = "strict"
full.pfToken = "1234567890123"
full.knownNetworks = ["a"]
full.networkProfiles = ["a": "trusted"]
if let data = try? JSONEncoder.pretty.encode(full),
   let back = try? JSONDecoder().decode(Config.self, from: data) {
    expectEqual(back.pfToken, "1234567890123", "токен pf переживает запись/чтение")
    expectEqual(back.baseProfile, "strict", "профиль переживает запись/чтение")
    expect(back.enabled && back.knownNetworks == ["a"], "флаги переживают запись/чтение")
} else {
    expect(false, "round-trip конфига не собрался")
}

// MARK: - Выбор профиля

print("Config: какой профиль применяется")
func profile(_ ssid: String, base: String, unknown: String, known: [String], bound: [String: String]) -> String {
    var c = Config()
    c.baseProfile = base
    c.unknownProfile = unknown
    c.knownNetworks = known
    c.networkProfiles = bound
    c.lastSSID = ssid
    return c.appliedProfile
}
expectEqual(profile("fh_home", base: "trusted", unknown: "strict", known: ["fh_home"], bound: [:]),
            "trusted", "доверенная сеть -> базовый профиль")
expectEqual(profile("cafe", base: "trusted", unknown: "strict", known: [], bound: [:]),
            "strict", "незнакомая сеть -> строгий профиль")
expectEqual(profile("cafe", base: "trusted", unknown: "strict", known: ["cafe"], bound: ["cafe": "standard"]),
            "standard", "привязанная сеть важнее доверия")
expectEqual(profile("", base: "trusted", unknown: "strict", known: [], bound: [:]),
            "trusted", "без связи профиль не важен")
// Проводная сеть приходит псевдонимом и обязана попасть в «незнакомые»
expectEqual(profile(NetworkClassifier.wiredName, base: "trusted", unknown: "strict", known: [], bound: [:]),
            "strict", "проводная сеть не считается домашней")
expectEqual(profile(NetworkClassifier.wiredName, base: "trusted", unknown: "strict",
                    known: [NetworkClassifier.wiredName], bound: [:]),
            "trusted", "проводную сеть можно доверить")

// MARK: - Классификатор сети (GUI)

print("NetworkClassifier: чем является сеть")
expectEqual(NetworkClassifier.networkName(primary: "en0", wifiName: "en0", ssid: "fh_home"),
            "fh_home", "Wi-Fi с именем")
expectEqual(NetworkClassifier.networkName(primary: "en5", wifiName: "en0", ssid: ""),
            NetworkClassifier.wiredName, "кабель вместо Wi-Fi")
expectEqual(NetworkClassifier.networkName(primary: "bridge0", wifiName: "en0", ssid: "fh_home"),
            NetworkClassifier.wiredName, "мост Thunderbolt — не домашний Wi-Fi")
expectEqual(NetworkClassifier.networkName(primary: "utun4", wifiName: "en0", ssid: "fh_home"),
            "fh_home", "VPN поверх Wi-Fi не меняет сеть")
expectEqual(NetworkClassifier.networkName(primary: "en0", wifiName: "en0", ssid: ""),
            NetworkClassifier.unnamedWiFiName, "Wi-Fi без SSID (нет геолокации) — неизвестная сеть")
expectEqual(NetworkClassifier.networkName(primary: "", wifiName: "en0", ssid: ""),
            "", "нет маршрута — считаем офлайн")

// Имя именем, а интерфейс обязан различать «сети нет», «провод» и «Wi-Fi без
// имени»: на одной строке «пусто» приложение писало «Wi-Fi не подключён»
// машине, подключённой кабелем.
expectEqual(NetworkClassifier.classify(primary: "", wifiName: "", ssid: ""),
            .offline, "нет маршрута по умолчанию — сети нет")
expectEqual(NetworkClassifier.classify(primary: "en5", wifiName: "en0", ssid: ""),
            .wired, "кабель — это не «Wi-Fi не подключён»")
expectEqual(NetworkClassifier.classify(primary: "en0", wifiName: "en0", ssid: ""),
            .wifiAnonymous, "Wi-Fi есть, имени нет (скрытая сеть или нет геолокации)")
expectEqual(NetworkClassifier.classify(primary: "en0", wifiName: "en0", ssid: "fh_home"),
            .wifi(name: "fh_home"), "Wi-Fi с именем")
expectEqual(NetworkClassifier.classify(primary: "utun5", wifiName: "en0", ssid: ""),
            .tunnel(local: NetworkClassifier.wiredName), "туннель без имени сети — провод")
expect(NetworkKind.wifi(name: "x").isAnonymousWiFi == false,
       "именованный Wi-Fi не считается безымянным")
expect(NetworkKind.wifiAnonymous.isAnonymousWiFi, "безымянный Wi-Fi помечен как таковой")

// MARK: - Правила

print("Rules: сборка правил")
let sample = ["93.184.216.34", "2606:2800:220:1:248:1893:25c8:1946", "1.2.3.4"]
for p in ["trusted", "standard", "strict"] {
    let r = Rules.anchorRules(profile: p, adActive: true, addresses: sample)
    expect(r.contains("block drop in quick all"), "\(p): входящие по умолчанию закрыты")
    expect(r.contains("block drop out quick log inet to { "), "\(p): исходящие блокируются списком адресов")
    expect(r.contains("block drop in quick log inet from { "), "\(p): ответы из списка блокируются")
    expect(!r.contains("pass in quick all"), "\(p): нет тотального пропуска входящих")
}
// Таблицы в якоре на macOS не работают: правило остаётся привязанным к таблице
// уровня main и не видит наполнение. Проверено живьём четырьмя способами.
let withAddrs = Rules.anchorRules(profile: "standard", adActive: true, addresses: sample)
expect(!withAddrs.contains("table <"), "правила не ссылаются на объявленные таблицы")
expect(withAddrs.contains("2606:2800:220:1:248:1893:25c8:1946"), "IPv6-адрес в отдельном правиле inet6")
expect(withAddrs.contains("block drop out quick log inet6 to { "), "списки разделены по семействам")
// `proto ip` и `proto ipv6` pf отвергает как «proto 0 cannot be used», и весь
// ruleset не загружается. Семейство задают квалификаторами inet / inet6.
expect(!withAddrs.contains("proto ip") && !withAddrs.contains("proto ipv6"),
       "в блокирующих правилах нет proto ip — иначе pf отклонит ruleset")
let v4Line = withAddrs.split(separator: "\n").first { $0.contains("inet to {") }.map(String.init) ?? ""
expect(!v4Line.contains("2606:"), "в inet-правило не попал ipv6-адрес")
expect(Rules.anchorRules(profile: "standard", adActive: true, addresses: []).contains("block drop in quick all"),
       "пустой список не ломает ruleset синтаксической ошибкой")
expect(!Rules.anchorRules(profile: "standard", adActive: true, addresses: []).contains("inet to {"),
       "пустой список не даёт правил блокировки")
// modulate state на macOS с TCP offload ломает передачу данных: рукопожатие
// проходит, а HTTP виснет. Исходящие — только keep state.
expect(Rules.commonPass.contains("keep state"), "исходящие создают состояние через keep state")
expect(!Rules.commonPass.contains("modulate"), "в правилах нет modulate state")
let trusted = Rules.anchorRules(profile: "trusted", adActive: true, addresses: sample)
let strict = Rules.anchorRules(profile: "strict", adActive: true, addresses: sample)
expect(trusted.count > strict.count, "домашний профиль шире строгого на правило подсети")
let noAds = Rules.anchorRules(profile: "trusted", adActive: false, addresses: sample)
expect(!noAds.contains("93.184.216.34"), "без блокировки рекламы адресов в правилах нет")

// Один список адресуется двумя правилами (исходящий и ответ), но не бесконечным
// одним: pf ограничивает длину строки правила (`PF_RULE_LINE_MAX` = 65535), и
// список «на все 3000 доменов» одной строкой не загружается вообще — ядро
// отклоняет весь ruleset якоря. Поэтому адреса режутся на части.
let many = (1...2000).map { "10.\(($0 >> 8) & 255).\($0 & 255).1" }
let big = Rules.blockRules(many)
expectEqual(big.count, 4, "2000 адресов -> две части по два правила (исходящее + ответ)")
expectEqual(Set(big.flatMap { line -> [String] in
    line.components(separatedBy: "{ ").last?.components(separatedBy: " }").first?
        .components(separatedBy: ", ") ?? []
}).count, 2000, "в частах все адреса, ни один не потерян и не повторён")
for line in big {
    expect(line.utf8.count < 60000, "строка правила (\(line.utf8.count) Б) в пределах лимита pf")
}
expectEqual(Rules.blockRules((1...Rules.addressesPerRule).map { "10.0.\(($0 >> 8) & 255).\($0 & 255)" }).count,
            2, "ровно один част по умалчиваемому размеру -> по правилу на направление")

// Имя профиля не должно уметь протекать в текст правил
let injected = Rules.anchorRules(profile: "trusted\npass in quick all", adActive: false)
expect(!injected.contains("pass in quick all"), "профиль-мусор не добавляет правил")

// Входящие high-порты: раньше `pass in quick proto tcp from any port 32767:65535`
// трактовал диапазон как порт ИСТОЧНИКА и пропускал входящие соединения от
// кого угодно (клиентский эфемерный порт > 32767).
for p in ["trusted", "standard", "strict"] {
    let r = Rules.anchorRules(profile: p, adActive: false)
    expect(!r.contains("from any port 32767:65535"),
           "\(p): нет правила, открывающего входящие по порту источника")
    expect(!r.contains("from any to any"), "\(p): нет тотального пропуска")
}
let trustedHasLan = Rules.anchorRules(profile: "trusted", adActive: false)
    .contains("from { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }")
expect(trustedHasLan, "trusted разрешает локальную сеть явно")
expect(!Rules.anchorRules(profile: "strict", adActive: false)
        .contains("10.0.0.0/8"), "strict не открывает локальную сеть")

// MARK: - Путь якоря

print("Rules: куда реально грузить правила")
// pf разрешает вложенные имена относительно родителя: `anchor "com.fortress"`
// внутри com.apple/firewall — это com.apple/firewall/com.fortress. Правила,
// загруженные в верхний com.fortress, ядром не разбираются вообще.
expectEqual(ANCHOR, "com.apple/firewall/com.fortress", "полный путь живого якоря")
expectEqual(ANCHOR_LEAF, "com.fortress", "имя в монтирующей строке")
expect(Rules.mountRule.contains("anchor \"com.fortress\""), "монтирующая строка использует короткое имя")
expect(!Rules.mountRule.contains(ANCHOR), "в mount-правиле нет полного пути — иначе якорь не смонтируется")

// MARK: - Разбор счётчиков pf

print("SelfTest: чтение счётчиков правил")
// pf печатает правило и его счётчик разными строками. Кто ищет Evaluations в
// строке правила, всегда получает ноль — на этом уже обжёгся самодиагностика.
let pfDump = """
No ALTQ support in kernel
ALTQ related functions disabled
block drop out quick log inet to <__automatic_1a2b3c4d>
  [ Evaluations: 1200      Packets: 7         Bytes: 420        States: 0     ]
  [ Inserted: uid 0 pid 42 ]
block drop in quick log inet from { 1.2.3.4, 5.6.7.8 }
  [ Evaluations: 900       Packets: 3         Bytes: 180        States: 0     ]
pass out quick all flags S/SA keep state
  [ Evaluations: 50000     Packets: 40000     Bytes: 9999       States: 400   ]
block drop in quick all
  [ Evaluations: 88        Packets: 88        Bytes: 4400       States: 0     ]
"""
let counters = SelfTest.parseCounters(pfDump)
expectEqual(counters.evaluations, 2100, "Evaluations суммируются по правилам со списком")
expectEqual(counters.packets, 10, "Packets — реально дропнутые пакеты")
let empty = SelfTest.parseCounters("No ALTQ support in kernel\n")
expectEqual(empty.evaluations + empty.packets, 0, "пустой вывод — нули, без паники")

print("Pfctl: имена таблиц якоря")
// `-s Tables -vv` печатает `флаги  имя  якорь`, а всё остальное — строками с
// отступом. По этим именам читают содержимое и снимают таблицы перед
// перезагрузкой: `-F tables` этот pfctl не понимает.
let tablesDump = """
No ALTQ support in kernel
ALTQ related functions disabled
c-a-r-	__automatic_eaaa2324_0	com.apple/firewall/com.fortress
	Addresses:   1641
	References:  [ Anchors: 0	Rules: 1	]
c-a-r-	__automatic_eaaa2324_1	com.apple/firewall/com.fortress
	Addresses:   1641
-p----	someone_elses_table	com.apple/firewall
"""
expectEqual(Pfctl.parseTableNames(tablesDump, anchor: ANCHOR).count, 2,
            "из вывода взяты только таблицы нашего якоря")
expect(Pfctl.parseTableNames(tablesDump, anchor: ANCHOR).allSatisfy { $0.hasPrefix("__automatic_") },
      "имена автоматических таблиц распознаны")
expectEqual(Pfctl.parseTableNames(tablesDump, anchor: "нет-такого").count, 0,
            "чужой якорь не отдаёт таблиц")

// MARK: - Разбор вывода pf для статуса

print("Pfctl: чем отличается смонтированный якорь от пустого")
// `-s rules` родителя печатает и вложенные якоря вместе с их правилами. Если
// искать монтирующую строку простым contains, чужие слова anchor вложенных
// правил сойдут за нашу, и демон решит, что монтировать уже нечего.
let parentDump = """
No ALTQ support in kernel
ALTQ related functions disabled
anchor "com.apple/firewall" all
block drop in quick all
anchor "com.fortress"
  block drop out quick log inet to <__automatic_ab12>
  pass in quick on lo0
"""
expect(Pfctl.hasMountRule(parentDump, leaf: "com.fortress"), "монтирующая строка найдена")
expect(!Pfctl.hasMountRule(parentDump.replacingOccurrences(of: "anchor \"com.fortress\"",
                                                           with: "pass in quick inet proto tcp"), leaf: "com.fortress"),
       "без своей строки монтировать нужно")
// Индентированная строка — правило внутри чужого якоря, а не наш mount.
expect(!Pfctl.hasMountRule("  anchor \"com.fortress\"", leaf: "com.fortress"),
       "вложенная строка чужого якоря не считается нашей")
expect(Pfctl.hasRules(text: parentDump), "в Rules-дампе есть правила Fortress")
expect(!Pfctl.hasRules(text: "No ALTQ support in kernel\n"), "пустой якорь не считается загруженным")

print("Pfctl: адреса живых состояний")
// Самодиагностика не берёт в цели адрес с состоянием: пакет забирает state
// lookup, правило не оценивается, и честный ответ превращается в «не работает».
expectEqual(Pfctl.endpointAddress("93.184.216.34:443"), "93.184.216.34", "IPv4 с портом")
expectEqual(Pfctl.endpointAddress("[2001:db8::1]:443"), "2001:db8::1", "IPv6 в скобках")
expectEqual(Pfctl.endpointAddress("fe80::1%en0:0"), "fe80::1", "зона и порт IPv6 отбрасываются")
expectEqual(Pfctl.endpointAddress("udp"), nil, "протокольное слово не адрес")

print("SelfTest: что считается адресом")
// С hex-буквами IPv6 раньше не проходил проверку, и самодиагностика видела
// «список блокировки пуст», а восстановление адресов с диска съедало IPv4-часть.
expect(SelfTest.isIPAddress("2001:db8::1"), "IPv6 с буквами — адрес")
expect(SelfTest.isIPAddress("2606:4700:4700::64"), "реальный Cloudflare-адрес — адрес")
expect(!SelfTest.isIPAddress("fe80::1%en0"), "зона — не адрес: её срезают на разборе вывода pf")
expect(SelfTest.isIPAddress("fe80::1"), "IPv6 link-local — адрес")
expect(SelfTest.isIPAddress("93.184.216.34"), "IPv4 — адрес")
expect(!SelfTest.isIPAddress("93.184.216.256"), "октет больше 255 — не адрес")
expect(!SelfTest.isIPAddress("93.184.216"), "три октета — не адрес")
expect(!SelfTest.isIPAddress("ads.example.com"), "домен — не адрес")
expect(!SelfTest.isIPAddress("93.184.216.34;rm"), "мусор с разделителем — не адрес")
expect(SelfTest.isRoutable("2001:db8::1"), "глобальный IPv6 годится для проверки")
expect(!SelfTest.isRoutable("fe80::1"), "link-local не годится")
expect(!SelfTest.isRoutable("169.254.1.1"), "APIPA не годится")

// MARK: - Разбор счётчиков для частов

print("SelfTest: счётчики правил после дробления списка")
// После частовки правил больше, а суммировать надо их все — иначе «защита не
// работает» на ровно том списке, который аккуратно порезали.
let chunked = """
block drop out quick log inet to <__automatic_a1_0>
  [ Evaluations: 100       Packets: 5         Bytes: 300        States: 0     ]
block drop in quick log inet from <__automatic_a1_0>
  [ Evaluations: 200       Packets: 7         Bytes: 420        States: 0     ]
block drop out quick log inet to <__automatic_a1_1>
  [ Evaluations: 50        Packets: 2         Bytes: 120        States: 0     ]
pass in quick on lo0
block drop in quick all
  [ Evaluations: 999       Packets: 999       Bytes: 999        States: 0     ]
"""
let mixedRules = chunked + """

pass out quick inet from any to <__automatic_dns>
block drop out log quick inet from any to 203.0.113.7
"""
expectEqual(SelfTest.destinations(mixedRules),
            ["<__automatic_a1_0>", "<__automatic_a1_1>", "203.0.113.7"],
            "только исходящие блокировки, без таблиц разрешений")
let endpoints = ["1.0.0.1", "1.1.1.1"]
let fallback = SelfTest.checkService(endpoints, blocked: ["1.0.0.1"]) { $0 == "1.1.1.1" }
expect(fallback.reachable == "1.1.1.1" && fallback.conflicts.isEmpty, "второй IP сервиса ответил")
let outage = SelfTest.checkService(endpoints, blocked: []) { _ in false }
expect(outage.reachable == nil && outage.conflicts.isEmpty, "таймаут без совпадений не доказывает блокировку")
let conflict = SelfTest.checkService(endpoints, blocked: ["1.1.1.1"]) { _ in false }
expectEqual(conflict.conflicts, ["1.1.1.1"], "недоступный IP найден в исходящем правиле")
let noDNS = SelfTest.checkService([], blocked: []) { _ in true }
expect(noDNS.reachable == nil && noDNS.conflicts.isEmpty, "пустой DNS не означает блокировку")

expectEqual(SelfTest.parseCounters(chunked, outboundOnly: true).packets, 7, "входящие пакеты не подтверждают исходящую блокировку")
let chunkCounters = SelfTest.parseCounters(chunked)
expectEqual(chunkCounters.evaluations, 350, "сумма по всем частам списка")
expectEqual(chunkCounters.packets, 14, " дропнутые пакеты всех частов")

// MARK: - Разрешённые URL списков

print("Lists: какие URL демон вправе скачать")
expect(ListsScheduler.isAllowedURL("https://adaway.org/hosts.txt"), "обычный https-список разрешён")
expect(!ListsScheduler.isAllowedURL("file:///etc/passwd"), "file:// запрещён")
expect(!ListsScheduler.isAllowedURL("https://localhost:8080/x"), "localhost под запретом (root-SSRF)")
expect(!ListsScheduler.isAllowedURL("http://192.168.0.1/admin"), "внутренняя сеть под запретом")
expect(!ListsScheduler.isAllowedURL("https://10.0.0.5/list"), "внутренняя сеть 10/8 под запретом")
expect(!ListsScheduler.isAllowedURL("https://example.com/a b"), "пробел в URL — не аргумент curl")
expect(!ListsScheduler.isAllowedURL("https://example.com/a;b"), "точка с запятой отсекалась и раньше")

// MARK: - Инфраструктурный фильтр

print("InfraAllowlist: фильтрация инфраструктурных адресов")
// 1. классы адресов, блокировать которые нельзя в принципе
for ip in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.1", "169.254.1.1", "fe80::1", "224.0.0.251", "ff02::fb"] {
    expect(InfraAllowlist.isNonRoutable(ip), "\(ip) — служебный, блокировать нельзя")
}
for ip in ["64.233.184.119", "142.250.154.100", "2606:4700:4700::64"] {
    expect(!InfraAllowlist.isNonRoutable(ip), "\(ip) — обычный внешний адрес")
}
// 2. резолв реальных сервисов: их адреса и публичные DNS обязаны остаться за пределами таблицы
// Один резолв на оба набора: два независимых `Resolver.resolve` возвращают
// разные адреса CDN, и тест «критический адрес в allow» падал через раз.
let (allow, criticalList) = InfraAllowlist.addressesAndCritical()
expect(allow.contains("1.1.1.1") || allow.contains("8.8.8.8"), "защищённый набор содержит публичные DNS")
let critical = Set(criticalList)
expect(!critical.isEmpty, "критические сервисы резолвятся")
for ip in critical where InfraAllowlist.isNonRoutable(ip) == false {
    expect(allow.contains(ip), "адрес критического сервиса \(ip) не попадёт в блокировку")
}
// 3. фильтрация на живом содержимом списка: ни один разрешённый адрес не должен пройти
let currentAddrs = (try? String(contentsOfFile: ADS_ADDRS_FILE, encoding: .utf8))?
    .split(separator: "\n").map(String.init) ?? []
if !currentAddrs.isEmpty {
    let kept = InfraAllowlist.filter(currentAddrs, allow: allow)
    expect(Set(kept).isDisjoint(with: critical), "ни один адрес критического сервиса не остался в списке")
    let text = Rules.blockRules(kept).joined(separator: "\n")
    for ip in critical where InfraAllowlist.isNonRoutable(ip) == false {
        expect(!text.contains(ip), "критический адрес \(ip) не попал в текст правил")
    }
    print("  (адресов в списке: было \(currentAddrs.count), станет \(kept.count))")
} else {
    print("  (\(ADS_ADDRS_FILE) ещё не собран — проверка на живом списке пропущена)")
}

// MARK: - Валидация доменов

print("Проверка доменов")
expect(isValidDomain("example.com"), "обычный домен принят")
expect(isValidDomain("sub.domain.example.com"), "вложенный домен принят")
expect(!isValidDomain("ab"), "слишком короткий отклонён")
expect(!isValidDomain(".example.com"), "точка в начале отклонена")
expect(!isValidDomain("example.com."), "точка в конце отклонена")
expect(!isValidDomain("example.com\npass in quick all"), "перенос строки отклонён")
expect(!isValidDomain("bad;rm -rf"), "спецсимволы отклонены")
expect(!isValidDomain("http://example.com"), "URL вместо домена отклонён")

// MARK: - Валидация URL списков (SSRF и инъекции)

print("ListsScheduler: что можно скачивать от root")
for good in ["https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts",
             "https://adaway.org/hosts.txt",
             "http://example.com/list.txt"] {
    expect(ListsScheduler.isAllowedURL(good), "разрешён: \(good)")
}
for bad in ["https://a$(id)b/x", "https://`id`.example/x", "https://localhost/x",
            "https://localhost./x", "https://2130706433/x", "https://0x7f000001/x",
            "https://[::ffff:127.0.0.1]/x", "https://192.168.1.1/x", "https://10.0.0.5/x",
            "https://example.com/x;rm -rf /", "file:///etc/passwd"] {
    expect(!ListsScheduler.isAllowedURL(bad), "отклонён: \(bad)")
}
expectEqual(ListsScheduler.literalAddress("2130706433"), "127.0.0.1", "десятичный IPv4 разобран")
expectEqual(ListsScheduler.literalAddress("0x7f000001"), "127.0.0.1", "шестнадцатеричный IPv4 разобран")
expectEqual(ListsScheduler.literalAddress("0177.0.0.1"), "127.0.0.1", "восьмеричный IPv4 разобран")
expectEqual(ListsScheduler.literalAddress("127.1"), "127.0.0.1", "сокращённый IPv4 разобран")
expect(!ListsScheduler.isAllowedURL("https://0177.0.0.1/x"), "восьмеричный loopback отклонён")
expect(!ListsScheduler.isAllowedURL("https://127.1/x"), "сокращённый loopback отклонён")
expect(ListsScheduler.isLocalHost("fe80::1"), "link-local v6 — внутренний")
expect(ListsScheduler.isLocalHost("::ffff:127.0.0.1"), "IPv4-mapped loopback — внутренний")
expect(!ListsScheduler.isLocalHost("example.com"), "обычное имя не считается внутренним")
expect(!ListsScheduler.isPublicAddress("100.64.0.1"), "CGNAT не публичный")
expect(ListsScheduler.isPublicAddress("93.184.216.34"), "обычный внешний адрес публичный")

print("ListsScheduler: сбои обновления")
func listResponse(_ payload: String, _ code: Int32 = 0, cached: String? = "old.example.org") -> (body: String?, failed: Bool) {
    ListsScheduler.select(ListsScheduler.decode(Data(payload.utf8), exitCode: code), cached: cached)
}
let updated = listResponse("new.example.org\nnew.example.org\n200")
expect(!updated.failed && updated.body == "new.example.org", "200 заменяет кэш без дублей")
let unchanged = listResponse("304")
expect(!unchanged.failed && unchanged.body == "old.example.org", "304 использует кэш")
expect(listResponse("304", cached: nil).failed, "304 без кэша не считается успехом")
for payload in ["", "200", "# comment\n200", "bad.example.org\n503", "partial.example.org\n206", "x304"] {
    let result = listResponse(payload)
    expect(result.failed && result.body == "old.example.org", "ошибка сохраняет кэш: \(payload)")
}
expect(listResponse("partial.example.org\n200", 28).failed, "таймаут отбрасывает частичный ответ")

print("uBlock Origin: только безусловные домены")
let browserFixture = """
||ads.example.org^
||ads.example.org^
||static.example.org/banner.js
||cdn.example.org^$third-party
||scripts.example.org^$script,domain=test.org
||192.168.1.1^
||*.example.org^
!#if env_safari
||conditional.example.org^
!#else
||other.example.org^
!#endif
||allowed.example.com^
@@||example.com^$domain=test.org
example.net##.banner
"""
expectEqual(ListsScheduler.browserDomains(browserFixture), ["ads.example.org"], "исключения, пути и контекст не переносятся в pf")
expectEqual(Set(Engine.defaultLists).count, 12, "12 разных подписок")
expect(Engine.browserLists.allSatisfy(ListsScheduler.isAllowedURL), "адреса официальных подписок допустимы")
expect(ListsScheduler.browserDomains("||ads.example.org^\n!#if test").isEmpty, "оборванный условный блок отклонён")

print("ListsScheduler: разбор списков")
expectEqual(ListsScheduler.parse("0.0.0.0\texample.com\n").sorted(), ["example.com"],
            "hosts-строка с табом разобрана")
expectEqual(ListsScheduler.parse("||ads.example.com^\n").sorted(), ["ads.example.com"],
            "AdGuard-строка разобрана")
expect(ListsScheduler.parse("127.0.0.1 localhost\n").isEmpty, "localhost отброшен")
// ABP-модификаторы раньше оставляли "$third-party" в имени домена, и правило
// молча отбрасывалось — HaGeZi и AdGuard DNS filter не давали ничего.
expectEqual(ListsScheduler.parse("||track.example.com^$third-party,script\n").sorted(),
            ["track.example.com"], "ABP-модификаторы отброшены, домен извлечён")
expectEqual(ListsScheduler.parse("||cdn.example.com^*/path/to/x\n").sorted(),
            ["cdn.example.com"], "ABP-путь отброшен, остался домен")
expect(ListsScheduler.parse("@@||good.example.com^\n").isEmpty, "исключение @@ не блокируется")
expect(ListsScheduler.parse("example.com##.ad-banner\n").isEmpty, "косметика ## не блокируется")
expect(ListsScheduler.parse("|http://example.com^\n").isEmpty, "URL-якорь не считается доменом")
expect(ListsScheduler.parse("/banner\\.gif/\n").isEmpty, "регулярка не блокируется")
expectEqual(ListsScheduler.parse("::1 v6.example.com\n").sorted(), ["v6.example.com"],
            "hosts-строка с ::1 разобрана")
expectEqual(ListsScheduler.parse("plain.example.org\n").sorted(), ["plain.example.org"],
            "простой домен разобран")
expectEqual(ListsScheduler.parse("example.net:8080\n").sorted(), ["example.net"],
            "порт отброшен")
expect(ListsScheduler.parse("# comment\n! comment\n[Adblock Plus]\n").isEmpty,
       "комментарии и заголовки пропущены")
// Формат OISD: "*." раньше считался разделителем и обнулял строку.
expectEqual(ListsScheduler.parse("*.tracker.example.com\n").sorted(),
            ["tracker.example.com"], "wildcard *.domain разобран")
expectEqual(ListsScheduler.parse("*.example.com\n*.example.com\n").count, 1,
            "дубликаты схлопнуты")

// MARK: - Адреса и зоны

print("SelfTest: разбор адресов")
expect(SelfTest.isIPAddress("93.184.216.34"), "IPv4 принят")
expect(SelfTest.isIPAddress("2606:4700:4700::1111"), "IPv6 принят")
expect(!SelfTest.isIPAddress("1::2::3"), "битый IPv6 отклонён")
expect(!SelfTest.isIPAddress(":::"), "пустой IPv6 отклонён")
expect(!SelfTest.isIPAddress("fe80::1%en0"), "зона — не часть адреса")
expect(!SelfTest.isIPAddress("1.2.3.4.5"), "пять октетов отклонены")

// MARK: - Целостность конфига

print("Config: целостность и миграция")
ConfigIntegrity.useKey([UInt8](repeating: 7, count: 32))
let tmpDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("fortress-tests-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
let cfgURL = tmpDir.appendingPathComponent("config.json")

var signedConfig = Config()
signedConfig.enabled = true
signedConfig.baseProfile = "strict"
signedConfig.blockAds = true
signedConfig.lists = ["https://example.com/hosts.txt"]
signedConfig.pfToken = "424242"
signedConfig.save(to: cfgURL)
let loadedConfig = Config.load(from: cfgURL)
expect(loadedConfig.enabled && loadedConfig.blockAds, "подписанный конфиг прочитан")
expectEqual(loadedConfig.pfToken, "424242", "токен переживает запись/чтение")
expectEqual(loadedConfig.lists, ["https://example.com/hosts.txt"], "списки переживают запись/чтение")

// Конфиг прошлой версии — без поля hmac. Обязан мигрировать, а не сбрасываться.
var legacy = Config()
legacy.enabled = true
legacy.baseProfile = "standard"
legacy.hmac = nil
if let legacyData = try? JSONEncoder.pretty.encode(legacy) {
    let legacyURL = tmpDir.appendingPathComponent("legacy.json")
    try? legacyData.write(to: legacyURL)
    let migrated = Config.load(from: legacyURL)
    expect(migrated.enabled && migrated.baseProfile == "standard",
           "конфиг без подписи мигрирует, а не сбрасывается")
    let after = Config.load(from: legacyURL)
    expect(after.enabled, "мигрированный конфиг перечитан после переподписи")
} else {
    expect(false, "legacy-конфиг не сериализуется")
}

// Совсем старый формат: поле `profile` вместо `baseProfile`.
let oldFormatURL = tmpDir.appendingPathComponent("old-format.json")
try? Data("{\"profile\":\"standard\",\"enabled\":true}".utf8).write(to: oldFormatURL)
let oldFormat = Config.load(from: oldFormatURL)
expect(oldFormat.baseProfile == "standard" && oldFormat.enabled,
       "поле profile старого формата перенесено в baseProfile")

// Порча подписанного файла не должна молча превращаться в «включено».
if var tampered = try? Data(contentsOf: cfgURL),
   let text = String(data: tampered, encoding: .utf8) {
    tampered = Data(text.replacingOccurrences(of: "\"strict\"", with: "\"trusted\"").utf8)
    let tamperedURL = tmpDir.appendingPathComponent("tampered.json")
    try? tampered.write(to: tamperedURL)
    let recovered = Config.load(from: tamperedURL)
    expect(!recovered.enabled && recovered.lists.isEmpty,
           "подмена конфига отклонена, работаем на дефолтах")
} else {
    expect(false, "подписанный конфиг не читается")
}

// MARK: - Итог

print("")
if failures == 0 {
    print("OK: \(checks) проверок пройдено")
    exit(0)
}
print("ПРОВАЛЕНО \(failures) из \(checks) проверок")
exit(1)
