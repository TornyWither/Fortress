import Foundation

/// Адреса, которые не имеют права попасть в таблицу блокировки, каким бы хорошим
/// ни был внешний список. Домены из StevenBlack/AdGuard резолвятся в те же IP,
/// что и легитимные сервисы (142.250.x — общий CDN Google, 1.1.1.1 — публичный
/// резолвер Cloudflare), поэтому без этого фильтра «включить защиту» равно
/// «потерять DNS и интернет».
enum InfraAllowlist {
    /// Явные адреса публичных резолверов: резолвить их имени нельзя, потому что
    /// сам резолв зависит именно от них.
    static let hardIPs: [String] = [
        "1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.121.10",
        "77.88.8.8", "77.88.8.7", "208.67.222.222", "208.67.220.220", "176.103.130.130",
        "2606:4700:4700::1111", "2606:4700:4700::1001", "2001:4860:4860::8888",
        "2001:4860:4860::8844", "2620:119:35::35", "2620:fe::fe",
    ]

    /// Сервисы, без которых ломается macOS, синхронизация и типовая работа в сети:
    /// берём их фактические IP — они часто сидят на тех же CDN-адресах, что и реклама.
    static let criticalHosts: [String] = [
        "apple.com", "www.apple.com", "icloud.com", "mask.icloud.com", "mzstatic.com",
        "www.google.com", "dns.google", "www.microsoft.com", "login.microsoftonline.com",
        "one.one.one.one", "www.cloudflare.com", "www.github.com", "accounts.google.com",
    ]

    /// Чистая функция: что уйдёт в pf-таблицу.
    static func filter(_ addresses: [String], allow: Set<String>) -> [String] {
        addresses.filter { !isNonRoutable($0) && !allow.contains($0) }
    }

    /// Больше двух доменов из списка на одном адресе — это общий сервер: CDN или
    /// anycast (104.16.0.0/12 у Cloudflare, 142.250.0.0/16 у Google). Таким списки
    /// и полезны, и вредны: блокировка общего адреса задевает легитимные сайты.
    static let sharedIpLimit = 2

    static func sharedIPs(_ map: [String: [String]]) -> Set<String> {
        var hits: [String: Int] = [:]
        for (_, ips) in map { for ip in ips { hits[ip, default: 0] += 1 } }
        return Set(hits.filter { $0.value > sharedIpLimit }.map { $0.key })
    }

    /// Служебные диапазоны блокировать нельзя: обрыв локальной связи и multicast.
    static func isNonRoutable(_ ip: String) -> Bool {
        if ip.contains("%") { return true }
        if ip.hasPrefix("fe80") || ip.hasPrefix("ff") || ip.hasPrefix("::") { return true }
        let v4 = ip.split(separator: ".").compactMap { Int($0) }
        guard v4.count == 4, v4.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return ip.contains(":") ? false : true }
        switch (v4[0], v4[1]) {
        case (10, _), (127, _), (0, _): return true
        case (169, 254): return true
        case (172, let b) where (16...31).contains(b): return true
        case (192, 168): return true
        case (198, 18), (198, 19), (224...239, _): return true
        default: return v4[0] >= 224
        }
    }

    /// Один резолв на оба набора: если резолвить критические хосты отдельно от
    /// `addresses()`, DNS успевает вернуть другой набор (CDN/anycast), и тест на
    /// «критический адрес не попал в блокировку» становится негарантированным.
    static func addressesAndCritical() -> (allow: Set<String>, critical: [String]) {
        let map = Resolver.resolveMap(criticalHosts, concurrency: 4)
        let critical = Array(Set(map.values.flatMap { $0 })).sorted()
        var allow = Set(hardIPs)
        allow.formUnion(critical)
        allow.formUnion(systemDNSservers())
        if let gw = defaultGateway() { allow.insert(gw) }
        return (allow, critical)
    }

    static func addresses() -> Set<String> {
        addressesAndCritical().allow
    }

    /// Инфраструктура без DNS-резолва (быстро): публичные резолверы, DNS,
    /// назначенные системой, и шлюз по умолчанию. Этого достаточно, чтобы
    /// правило «не блокировать свою сеть» работало в момент применения правил,
    /// когда резолв критических хостов может быть недоступен.
    static func localInfrastructure() -> [String] {
        var allow = Set(hardIPs)
        allow.formUnion(systemDNSservers())
        if let gw = defaultGateway() { allow.insert(gw) }
        return allow.sorted()
    }

    /// Резолверы, назначенные системой: блокировать их — значит убить DNS.
    static func systemDNSservers() -> [String] {
        guard let out = try? Shell.run("/usr/sbin/scutil", ["--dns"]) else { return [] }
        var res: [String] = []
        for line in out.split(separator: "\n") {
            guard let at = line.range(of: "nameserver") else { continue }
            let tail = String(line[at.upperBound...])
            guard let colon = tail.firstIndex(of: ":") else { continue }
            let ip = String(tail[tail.index(after: colon)...]).trimmed
            if SelfTest.isIPAddress(ip) { res.append(ip) }
        }
        return res
    }

    static func defaultGateway() -> String? {
        guard let out = try? Shell.run("/sbin/route", ["-n", "get", "default"]) else { return nil }
        for line in out.split(separator: "\n") {
            guard let at = line.range(of: "gateway:") else { continue }
            let gw = String(line[at.upperBound...]).trimmed
            return gw.isEmpty ? nil : gw
        }
        return nil
    }
}

enum Shell {
    /// Запуск с таймаутом и с чтением обоих пайпов: последовательное чтение
    /// stdout, а потом stderr встаёт намертво, если второй пайп заполнился.
    static func run(_ path: String, _ args: [String],
                    timeout: TimeInterval = 10) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
        } catch {
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()
            throw error
        }
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        let box = ShellBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            box.out = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            box.err = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning {
            p.terminate()
            Thread.sleep(forTimeInterval: 0.2)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        _ = group.wait(timeout: .now() + 3)
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "shell", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey:
                            (String(data: box.out + box.err, encoding: .utf8) ?? "").trimmed])
        }
        return String(data: box.out, encoding: .utf8) ?? ""
    }
}

private final class ShellBox {
    var out = Data()
    var err = Data()
}
