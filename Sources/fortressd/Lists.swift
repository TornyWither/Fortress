import Foundation
import Darwin

/// Периодическая автозагрузка внешних списков блокировки (hosts/AdGuard-формат).
final class ListsScheduler {
    static let shared = ListsScheduler()
    private var timer: Timer?

    let interval: TimeInterval = 6 * 3600

    func scheduleIfNeeded() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: interval, repeats: true) { _ in self.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func fetchNow() {
        queueAsyncFetch()
    }

    private func tick() {
        // Качаем списки только при включённой защите. Раньше демон ходил по
        // трём чужим URL сразу после установки, даже если защиту ни разу не
        // включали: сетевой трафик от имени пользователя без его запроса.
        let snap = Engine.shared.configSnapshot()
        guard snap.enabled, snap.autoUpdate, !snap.lists.isEmpty else { return }
        queueAsyncFetch()
    }

    /// Разумный предел ответа: hosts-файлы весят единицы мегабайт. Без него
    /// один «щедрый» URL превращается в гигабайты в памяти root-демона.
    static let maxListBytes = 16 * 1024 * 1024

    /// Аргументы curl без какого-либо shell. `--pinnedpubkey` здесь больше нет:
    /// TOFU-пиннинг не защищал от MITM (первый запрос шёл без пина, а при
    /// несовпадении пин молча перезаписывался) и требовал вызова `/bin/sh`,
    /// через который можно было выполнить команду от root.
    static func curlArgs(for url: String, useEtag: Bool = true) -> [String] {
        var args = ["-q", "-s", "-f", "-L", "--compressed", "--write-out", "%{http_code}",
                    "--proto", "=http,https",
                    "--proto-redir", "=http,https",
                    "--max-redirs", "3",
                    "--connect-timeout", "10", "--max-time", "150",
                    "--max-filesize", String(maxListBytes)]
        // Условный запрос: списки меняются пару раз в сутки, а качаются каждые
        // 6 часов по ~5 МБ каждый. С If-None-Match сервер отвечает 304 без тела,
        // и трафик на обновление падает до килобайт.
        if useEtag, let etag = etagPath(for: url) {
            args += ["--etag-compare", etag, "--etag-save", etag]
        } else if !useEtag, let etag = etagPath(for: url) {
            args += ["--etag-save", etag]
        }
        args.append(url)
        return args
    }

    /// Файл для ETag конкретного URL. Хэш устойчив между запусками (FNV-1a),
    /// поэтому имя файла не зависит от порядка списков.
    static func etagPath(for url: String) -> String? {
        let dir = APP_DIR + "/etags"
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir) {
            // Не смогли создать каталог — работаем без условных запросов,
            // а не с гарантированно пустой загрузкой.
            do {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            } catch { return nil }
        }
        guard fm.isWritableFile(atPath: dir) else { return nil }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in url.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return dir + "/" + String(hash, radix: 16) + ".etag"
    }

    private let fetchLock = NSLock()
    private var isFetching = false

    var fetching: Bool {
        fetchLock.lock()
        defer { fetchLock.unlock() }
        return isFetching
    }

    // Только один рабочий поток. Храним нормализованные строки без накладных
    // расходов Set на каждый источник. После перезапуска первый запрос полный.
    private var cache: [String: String] = [:]
    private var pending = false

    private func queueAsyncFetch() {
        fetchLock.lock()
        if isFetching { pending = true; fetchLock.unlock(); return }
        isFetching = true
        fetchLock.unlock()
        DispatchQueue.global(qos: .background).async {
            while true {
                self.update()
                self.fetchLock.lock()
                let again = self.pending
                self.pending = false
                self.isFetching = again
                self.fetchLock.unlock()
                if !again { return }
            }
        }
    }

    enum Response {
        case updated(String), unchanged, failed
    }

    static func decode(_ data: Data, exitCode: Int32, browser: Bool = false) -> Response {
        guard exitCode == 0, data.count >= 3, data.count <= maxListBytes + 3 else { return .failed }
        switch String(decoding: data.suffix(3), as: UTF8.self) {
        case "304" where data.count == 3: return .unchanged
        case "200":
            guard let body = String(data: data.dropLast(3), encoding: .utf8) else { return .failed }
            let domains = browser ? browserDomains(body) : parse(body)
            return domains.isEmpty ? .failed : .updated(domains.joined(separator: "\n"))
        default: return .failed
        }
    }

    static func select(_ response: Response, cached: String?) -> (body: String?, failed: Bool) {
        switch response {
        case .updated(let body): return (body, false)
        case .unchanged: return (cached, cached == nil)
        case .failed: return (cached, true)
        }
    }

    private func update() {
        let urls = Engine.shared.configSnapshot().lists
        let sources = Set(urls)
        cache = cache.filter { sources.contains($0.key) }
        var bytes = cache.values.reduce(0) { $0 + $1.utf8.count }
        var hits: [String: Int] = [:]
        var preferred = Set<String>()
        var failures = 0
        for url in sources.sorted() {
            guard Engine.shared.configSnapshot().lists == urls else { return }
            let old = cache[url]
            let result = Self.select(Self.fetch(url, conditional: old != nil), cached: old)
            if result.failed {
                failures += 1
                // curl мог записать ETag до ошибки передачи или разбора.
                if let path = Self.etagPath(for: url) { try? FileManager.default.removeItem(atPath: path) }
            }
            guard let body = result.body else { continue }
            bytes -= old?.utf8.count ?? 0
            cache[url] = nil
            if bytes + body.utf8.count <= 64 * 1024 * 1024 {
                cache[url] = body
                bytes += body.utf8.count
            }
            let domains = body.split(separator: "\n")
            if Engine.uBlockLists.contains(url) { preferred.formUnion(domains.map(String.init)) }
            if Engine.browserLists.contains(url) {
                logf("browser list \(URL(string: url)?.lastPathComponent ?? "?"): \(domains.count) доменов, кэш при сбое: \(result.failed)")
            }
            for domain in domains { hits[String(domain), default: 0] += 1 }
        }
        // Приоритет uBO только при подтверждении вторым источником.
        for domain in preferred where (hits[domain] ?? 0) >= 2 {
            hits[domain, default: 0] += sources.count
        }
        let ordered = hits.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.map { $0.key }
        Engine.shared.applyListDomains(ordered, sources: urls, failures: failures)
        logf("lists: \(sources.count) источников, ошибок: \(failures), доменов: \(ordered.count)")
    }

    private static func fetch(_ url: String, conditional: Bool) -> Response {
        guard isAllowedURL(url), let host = URL(string: url)?.host,
              hostIsPublic(host) else { return .failed }
        let useEtag = conditional
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = curlArgs(for: url, useEtag: useEtag)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failed }
        // Читаем с лимитом и закрываем процесс: тело больше предела не попадает
        // в память демона, а curl сам обрывает соединение по --max-filesize.
        var data = Data()
        let handle = out.fileHandleForReading
        let limit = maxListBytes + 4 // HTTP-код и один байт для проверки переполнения
        while data.count < limit {
            let chunk = handle.readData(ofLength: min(64 * 1024, limit - data.count))
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        if data.count >= limit {
            p.interrupt()
            try? handle.close()
        }
        // curl ограничен --max-time, но зависший процесс не должен держать
        // фоновую очередь загрузки списков: ждём и добиваем.
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning {
            p.interrupt()
            Thread.sleep(forTimeInterval: 0.2)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        return decode(data, exitCode: p.terminationStatus, browser: Engine.browserLists.contains(url))
    }

    // uBO: на уровне pf нельзя выразить контекст сайта, тип ресурса или путь.
    // Не исполняем !#include и пропускаем обе ветви браузерных условий.
    static func browserDomains(_ text: String) -> [String] {
        var blocked = Set<String>()
        var exceptions = Set<String>()
        var depth = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmed.lowercased()
            if line.hasPrefix("!#if ") { depth += 1; continue }
            if line == "!#endif" { depth = max(0, depth - 1); continue }
            let allow = line.hasPrefix("@@||")
            guard allow || (depth == 0 && line.hasPrefix("||") && line.hasSuffix("^")) else { continue }
            let rule = line.dropFirst(allow ? 4 : 2)
            let name = String(rule.prefix { $0 != "^" && $0 != "/" && $0 != "$" })
            guard isValidDomain(name), !SelfTest.isIPAddress(name), !name.contains(".."),
                  name.last?.isLetter == true, !name.contains("_") else { continue }
            if allow { exceptions.insert(name) }
            else if rule == name + "^" { blocked.insert(name) }
        }
        guard depth == 0 else { return [] }
        return blocked.filter { domain in
            var suffix = domain[...]
            while true {
                if exceptions.contains(String(suffix)) { return false }
                guard let dot = suffix.firstIndex(of: ".") else { return true }
                suffix = suffix[suffix.index(after: dot)...]
            }
        }
    }

    /// Разбор всех ходовых форматов блок-листов:
    /// - hosts: `0.0.0.0 domain`, `127.0.0.1 domain`, `::1 domain`;
    /// - plain domains: `domain.tld` (HaGeZi wildcard, OISD);
    /// - wildcard: `*.domain.tld` — блокирует домен и поддомены;
    /// - Adblock Plus: `||domain.tld^`, `||domain^$third-party,script`;
    /// - отбрасывается: комментарии `#`/`!`, заголовки `[...]`, исключения `@@`,
    ///   косметика `##`/`#@#`, регулярки `/.../`, якоря `|http://...`.
    ///
    /// Раньше строка вида `||ads.example.com^$third-party` после вырезания `||`
    /// и `^` оставалась с `$third-party` и молча отбрасывалась, поэтому
    /// AdGuard DNS filter и HaGeZi (ABP-формат) не давали почти ничего. А `*.`
    /// в начале (формат OISD) считалось разделителем и обнуляло строку.
    static func parse(_ text: String) -> [String] {
        var res = Set<String>()
        for raw in text.split(separator: "\n") {
            var line = String(raw).trimmed.lowercased()
            if line.isEmpty { continue }
            // Комментарии и заголовки списков.
            if line.hasPrefix("#") || line.hasPrefix("!") || line.hasPrefix("[") { continue }
            // Исключения и косметические правила — это не блокировка домена.
            if line.hasPrefix("@@") || line.hasPrefix("$") { continue }
            if line.contains("##") || line.contains("#?#") || line.contains("#@#") { continue }
            // Регулярки и scriptlet-правила.
            if line.hasPrefix("/") { continue }

            if line.hasPrefix("0.0.0.0") || line.hasPrefix("127.0.0.1")
                || line.hasPrefix("::1") || line.hasPrefix("255.255.255.255") {
                // hosts: между адресом и именем бывает пробел и таб.
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard let d = parts.dropFirst().first else { continue }
                line = String(d)
            } else if line.hasPrefix("||") {
                // ABP: ||domain^$modifiers — берём только домен.
                line.removeFirst(2)
            } else if line.hasPrefix("|") {
                // Якорь в начале (`|http://…`) — URL-правило, не домен.
                continue
            }

            // `*.example.com` (OISD, AdGuard wildcard) — это и есть домен.
            if line.hasPrefix("*.") {
                line.removeFirst(2)
            } else if line.hasPrefix("*") {
                line.removeFirst()
            }

            // Обрезаем по разделителям ABP: модификаторы, путь, якорь, комментарий.
            if let cut = line.firstIndex(where: { "^$|/ \t,".contains($0) }) {
                line = String(line[..<cut])
            }
            // Хвостовая звёздочка/порт не должны попасть в имя домена.
            if let star = line.firstIndex(of: "*") { line = String(line[..<star]) }
            if let colon = line.firstIndex(of: ":") { line = String(line[..<colon]) }

            line = line.trimmingCharacters(in: CharacterSet(charactersIn: "./ -"))
            if isValidDomain(line), line != "localhost" { res.insert(line) }
        }
        return Array(res)
    }

    /// Синтаксис URL. Проверка чистая (без DNS), чтобы её можно было тестировать;
    /// резолв и проверку адресов делает `fetch` через `hostIsPublic`.
    static func isAllowedURL(_ u: String) -> Bool {
        guard u.hasPrefix("https://") || u.hasPrefix("http://") else { return false }
        guard u.count < 512,
              !u.contains(";"), !u.contains(" "), !u.contains("\n"), !u.contains("\t") else {
            return false
        }
        guard let host = URL(string: u)?.host else { return false }
        let h = normalizeHost(host)
        guard isHostnameSyntax(h) else { return false }
        return !isLocalHost(h)
    }

    /// Хвостовая точка (`localhost.`) — валидная форма FQDN и прежний фильтр
    /// её пропускал.
    static func normalizeHost(_ host: String) -> String {
        var h = host.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    /// Только символы доменного имени. Отсекает `$()`, backticks, кавычки,
    /// `|`, `&` — всё, что раньше попадало в shell-строку.
    static func isHostnameSyntax(_ h: String) -> Bool {
        guard !h.isEmpty, h.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard h.rangeOfCharacter(from: allowed.inverted) == nil else { return false }
        guard !h.hasPrefix("."), !h.hasSuffix("."), !h.contains("..") else { return false }
        return true
    }

    /// «Внутренний» литерал или имя. Для имён резолв проверяется отдельно:
    /// DNS-rebinding остаётся теоретическим остатком (адрес проверяется до
    /// соединения, а не в момент), но числовые и IPv4-mapped формы закрыты.
    static func isLocalHost(_ host: String) -> Bool {
        let h = normalizeHost(host)
        guard !h.isEmpty else { return true }
        if h == "localhost" || h.hasSuffix(".local") || h.hasSuffix(".localdomain") {
            return true
        }
        if let ip = literalAddress(h) { return !isPublicAddress(ip) }
        return false
    }

    /// IPv4 в любом историческом формате (`2130706433`, `0x7f000001`, `0177.0.0.1`)
    /// и IPv6 (в т.ч. `::ffff:127.0.0.1`) — в канонический вид.
    static func literalAddress(_ host: String) -> String? {
        var h = normalizeHost(host)
        if h.hasPrefix("[") { h.removeFirst() }
        if h.hasSuffix("]") { h.removeLast() }
        if let zone = h.firstIndex(of: "%") { h = String(h[..<zone]) }

        if h.contains(":") {
            var addr = in6_addr()
            return inet_pton(AF_INET6, h, &addr) == 1 ? h : nil
        }

        // IPv4 во всех исторических формах: `1.2.3.4`, `127.1`, `2130706433`,
        // `0x7f000001`, `0177.0.0.1`. inet_pton понимает только канонический вид,
        // а curl/getaddrinfo — все остальные, поэтому разбираем сами.
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var numbers: [UInt32] = []
        for part in parts {
            guard let n = ipv4Component(String(part)) else { return nil }
            numbers.append(n)
        }
        guard let value = ipv4Value(numbers) else { return nil }
        return "\((value >> 24) & 255).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    private static func ipv4Component(_ s: String) -> UInt32? {
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            return UInt32(s.dropFirst(2), radix: 16)
        }
        if s.count > 1, s.hasPrefix("0") {
            return UInt32(s.dropFirst(), radix: 8)
        }
        return UInt32(s)
    }

    private static func ipv4Value(_ parts: [UInt32]) -> UInt32? {
        switch parts.count {
        case 1:
            return parts[0]
        case 2:
            guard parts[0] <= 255, parts[1] <= 0xFF_FFFF else { return nil }
            return parts[0] << 24 | parts[1]
        case 3:
            guard parts[0] <= 255, parts[1] <= 255, parts[2] <= 0xFFFF else { return nil }
            return parts[0] << 24 | parts[1] << 16 | parts[2]
        case 4:
            guard parts.allSatisfy({ $0 <= 255 }) else { return nil }
            return parts[0] << 24 | parts[1] << 16 | parts[2] << 8 | parts[3]
        default:
            return nil
        }
    }

    /// Глобально маршрутизируемый адрес. Всё остальное (loopback, RFC1918,
    /// CGNAT, link-local, ULA, multicast, документационные диапазоны) — не цель
    /// для загрузки списка от root.
    static func isPublicAddress(_ ip: String) -> Bool {
        if ip.contains(":") {
            let h = ip.lowercased()
            // IPv4-mapped IPv6 (`::ffff:185.199.108.133`) — это тот же IPv4.
            // Резолвер macOS отдаёт такие адреса при AF_INET6-запросе, и раньше
            // из-за них ЛЮБОЙ хост считался внутренним: все списки блокировки
            // молча отклонялись (0/7 URL).
            if h.hasPrefix("::ffff:"), h.contains(".") {
                return isPublicAddress(String(h.dropFirst("::ffff:".count)))
            }
            if h == "::" || h == "::1" { return false }
            if h.hasPrefix("fe80") || h.hasPrefix("fc") || h.hasPrefix("fd")
                || h.hasPrefix("ff") { return false }
            return true
        }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        switch (parts[0], parts[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (198, 18), (198, 19):
            return false
        case (100, 64...127), (172, 16...31):
            return false
        case (192, 0), (198, 51), (203, 0):
            return false
        default:
            return parts[0] < 224
        }
    }

    /// Имя должно резолвиться только в публичные адреса.
    static func hostIsPublic(_ host: String) -> Bool {
        let h = normalizeHost(host)
        if let ip = literalAddress(h) { return isPublicAddress(ip) }
        let ips = Resolver.resolve([h])
        return !ips.isEmpty && ips.allSatisfy { isPublicAddress($0) }
    }
}
