import Foundation

let SUBANCHOR = "com.apple/firewall"
/// Вложенные имена pf разрешает относительно родителя: `anchor "com.fortress"`,
/// смонтированный внутри com.apple/firewall, — это якорь
/// com.apple/firewall/com.fortress, а не одноимённый якорь верхнего уровня.
/// Правила поэтому грузим только по полному пути, иначе они висят в мёртвом
/// якоре и не участвуют в разборе трафика.
let ANCHOR_LEAF = "com.fortress"
let ANCHOR = SUBANCHOR + "/" + ANCHOR_LEAF
let APP_DIR = "/Library/Application Support/Fortress"
let CONFIG_PATH = APP_DIR + "/config.json"
let SOCKET_PATH = APP_DIR + "/fortress.sock"
let LOG_PATH = APP_DIR + "/fortressd.log"
let AD_DOMAINS_SEED = APP_DIR + "/ad_domains.seed"
/// Последний собранный список адресов блокировки. Нужен для перезапуска демона:
/// без него до завершения DNS-резолва блокировать нечего, и список «забывается»
/// при каждой загрузке системы.
let ADS_ADDRS_FILE = APP_DIR + "/ads.addrs"
/// Кэш DNS-резолва домен → IP с временем получения. Один цикл сборки — это
/// тысячи запросов; без кэша каждое включение защиты гоняло бы их заново.
let ADS_CACHE_FILE = APP_DIR + "/ads.cache"
/// Доменов, которые демон разрешает в IP за один цикл.
///
/// Потолок задаёт не число доменов, а время разбора правил в pf: он раскрывает
/// каждый адрес из списка `{ … }` в отдельную запись таблицы, и стоимость растёт
/// быстрее линейной. Замерено на этой машине (`pfctl -n -f`): 3000 адресов —
/// ~5 с, 6326 — ~21 с. При 6000 доменов загрузка правил выходила за таймаут,
/// правила не применялись, и якорь оставался пустым — «защита включена, а
/// блокировки нет». Поэтому 3000, а качество добираем отбором по консенсусу
/// списков (см. ListsScheduler): резолвятся самые «общие» рекламные домены.
let MAX_BLOCK_DOMAINS = 3000

struct Rules {
    static let header = "# Fortress — управляется приложением, не редактируйте вручную\n"

    /// Служебные разрешения, которые действуют при любом профиле.
    ///
    /// Здесь сознательно нет правил вида `pass in quick proto tcp from any port
    /// 32767:65535`, которые были раньше: `from any port` — это порт **источника**,
    /// а клиентские эфемерные порты как раз лежат выше 32767. Такое правило
    /// пропускало входящие соединения от кого угодно и делало финальный
    /// `block drop in quick all` декоративным. Локальная сеть целиком разрешена
    /// только профилем `trusted` (`lanPass`), там high-порты и так открыты.
    static let commonPass = """
    pass out quick all flags S/SA keep state
    pass in quick on lo0
    pass in quick inet proto udp from 224.0.0.0/4 port = 5353
    pass in quick inet6 proto udp from fe80::/10 port = 5353
    pass in quick proto udp from any port = 67 to any port 68
    pass in quick proto udp from any port = 68 to any port 67
    pass in quick proto udp from any port = 1900
    pass in quick inet proto icmp all icmp-type echoreq
    pass in quick inet6 proto icmp6 all
    """

    static let lanPass = """
    pass in quick inet from { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }
    pass in quick inet6 from fe80::/10
    """

    /// Блокировка по адресам. Список `{ a, b, c }` pf оформляет как автоматическую
    /// таблицу и привязывает к правилу в тот же момент: `pfctl -s Tables -vv`
    /// для такого правила показывает `References: [Rules: 1]` и все адреса внутри.
    /// Отдельная `table <имя>` внутри якоря на macOS не работает — правило к ней
    /// не привязывается (`Rules: 0`), блокировка молчит: Evaluations растут,
    /// Packets нулевые. Проверено живьём четырьмя способами наполнения.
    ///
    /// Одно правило на част адресов. Дробление нужно не «для красоты», а из-за
    /// жёсткого лимита pf: длина строки правила ограничена `PF_RULE_LINE_MAX`
    /// (65535 байт). Одна строка со всем списком на полном curated-наборе
    /// (3000 доменов -> десятки тысяч адресов) переполняет её, и pf отклоняет
    /// весь ruleset якоря — то есть защита не загружается целиком, а не частично.
    /// Часть по ~1500 адресов (~26 КБ строки) оставляет двукратный запас, а
    /// `Evaluations`/`Packets` самодиагностика суммирует по всем правилам со
    /// списком, поэтому счёт не меняется.
    static let addressesPerRule = 1500

    static func blockRules(_ addresses: [String]) -> [String] {
        var lines: [String] = []
        let v4 = addresses.filter { !$0.contains(":") }.sorted()
        let v6 = addresses.filter { $0.contains(":") && !$0.contains("%") }.sorted()
        for (family, list) in [("inet", v4), ("inet6", v6)] {
            var i = 0
            while i < list.count {
                let chunk = list[i..<min(i + addressesPerRule, list.count)]
                i += addressesPerRule
                let joined = chunk.joined(separator: ", ")
                lines.append("block drop out quick log \(family) to { \(joined) }")
                lines.append("block drop in quick log \(family) from { \(joined) }")
            }
        }
        return lines
    }

    /// Разрешения, которые обязаны стоять **до** блокировки, иначе «защита»
    /// может отрезать саму сеть:
    /// - DNS (53/853) в любую сторону, даже если адрес резолвера попал в список:
    ///   без DNS не работает ни проверка сети, ни загрузка списков;
    /// - DHCPv6 (546/547) — после перезагрузки macOS поднимает IPv6-адрес
    ///   именно так, а прежние правила его не пропускали;
    /// - адреса текущей инфраструктуры: шлюз, системные DNS и публичные
    ///   резолверы. Они не должны блокироваться никогда.
    ///
    /// Эти правила идут первыми, поэтому выигрывают у `block drop out quick`.
    static func servicePass(allow: [String]) -> [String] {
        var lines = [
            "pass out quick proto { tcp udp } to any port 53",
            "pass out quick proto tcp to any port 853",
            "pass in quick proto udp from any port = 547 to any port = 546",
            "pass in quick proto udp from any port = 546 to any port = 547",
        ]
        lines.append(contentsOf: addressPass(allow))
        return lines
    }

    /// `pass out` только наружу: ответы DNS/HTTP возвращаются по state, а
    /// входящие соединения с этих адресов по-прежнему закрыты.
    static func addressPass(_ addresses: [String]) -> [String] {
        var lines: [String] = []
        let v4 = addresses.filter { !$0.contains(":") }.sorted()
        let v6 = addresses.filter { $0.contains(":") && !$0.contains("%") }.sorted()
        for (family, list) in [("inet", v4), ("inet6", v6)] {
            var i = 0
            while i < list.count {
                let chunk = list[i..<min(i + addressesPerRule, list.count)]
                i += addressesPerRule
                lines.append("pass out quick \(family) to { \(chunk.joined(separator: ", ")) }")
            }
        }
        return lines
    }

    static func anchorRules(profile: String, adActive: Bool, addresses: [String] = [],
                            allow: [String] = []) -> String {
        var lines: [String] = [header]
        lines.append(contentsOf: servicePass(allow: allow))
        if adActive {
            lines.append(contentsOf: blockRules(addresses))
        }
        lines.append(commonPass)
        if profile == "trusted" {
            lines.append(lanPass)
        }
        lines.append("block drop in quick all")
        return lines.joined(separator: "\n") + "\n"
    }

    static var mountRule: String { header + "anchor \"\(ANCHOR_LEAF)\"\n" }
}
