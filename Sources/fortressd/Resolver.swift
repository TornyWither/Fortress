import Foundation
import Darwin

enum Resolver {
    static func resolve(_ domains: [String]) -> [String] {
        var addrs = Set<String>()
        for domain in domains {
            for family in [AF_INET, AF_INET6] {
                var hints = addrinfo()
                memset(&hints, 0, MemoryLayout<addrinfo>.size)
                hints.ai_family = family
                hints.ai_socktype = SOCK_STREAM
                var res: UnsafeMutablePointer<addrinfo>?
                if getaddrinfo(domain, nil, &hints, &res) == 0 {
                    var cur = res
                    var count = 0
                    while let ai = cur, count < 32 {
                        var host = [Int8](repeating: 0, count: Int(NI_MAXHOST))
                        if getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen,
                                       &host, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST) == 0 {
                            let ip = String(cString: host)
                            // `::ffff:a.b.c.d` — дубликат IPv4-ответа, не отдельный адрес.
                            if !ip.lowercased().hasPrefix("::ffff:") { addrs.insert(ip) }
                        }
                        cur = ai.pointee.ai_next
                        count += 1
                    }
                    if let res { freeaddrinfo(res) }
                }
            }
        }
        return Array(addrs).sorted()
    }

    /// Параллельное разрешение (для больших списков). Результат — union всех адресов.
    static func resolveParallel(_ domains: [String], concurrency: Int) -> [String] {
        var merged = Set<String>()
        for (_, ips) in resolveMap(domains, concurrency: concurrency) { merged.formUnion(ips) }
        return merged.sorted()
    }

    /// То же, но с сохранением того, сколько доменов пришло в каждый адрес:
    /// общий адрес (CDN/anycast) блокировать нельзя — задев все сайты на нём.
    static func resolveMap(_ domains: [String], concurrency: Int) -> [String: [String]] {
        let group = DispatchGroup()
        let q = DispatchQueue(label: "resolver", attributes: .concurrent)
        let lock = NSLock()
        let box = MapBox()
        let chunk = max(1, domains.count / max(1, concurrency))
        var i = 0
        while i < domains.count {
            let batch = Array(domains[i..<min(i + chunk, domains.count)])
            i += chunk
            group.enter()
            q.async {
                for d in batch {
                    let ips = resolve([d])
                    lock.lock(); box.map[d] = ips; lock.unlock()
                }
                group.leave()
            }
        }
        group.wait()
        return box.map
    }
}

private final class MapBox {
    var map: [String: [String]] = [:]
}
