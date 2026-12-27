import Foundation
import Darwin

/// Проверка «а работает ли», а не «загружены ли правила»: правила в якоре могут
/// стоять, а трафик — проходить. И наоборот: правила могут перекрыть легитимный
/// доступ, поэтому проверяем обе стороны сразу.
enum SelfTest {
    /// Независимые контрольные сервисы.
    static let guardDomains = ["www.apple.com", "www.google.com", "one.one.one.one"]

    static func run(snapshot: Engine.StateSnapshot) -> [String: Any] {
        var out: [String: Any] = ["ok": true, "pfEnabled": Pfctl.isEnabled()]
        guard snapshot.enabled else {
            out["verdict"] = "off"
            out["detail"] = "Защита выключена — проверять нечего"
            return out
        }

        guard out["pfEnabled"] as? Bool == true else {
            out["verdict"] = "inconclusive"
            out["detail"] = "Не удалось подтвердить, что пакетный фильтр pf активен."
            return out
        }
        guard snapshot.blockingActive else {
            out["verdict"] = "inconclusive"
            out["detail"] = "Блокировка адресов выключена. Для этой проверки нужна активная блокировка."
            return out
        }
        guard let blockedList = blockAddresses() else {
            out["verdict"] = "inconclusive"
            out["detail"] = "Не удалось прочитать правила блокировки pf. Повторите проверку."
            return out
        }
        out["blockAddresses"] = blockedList.count
        let banned = Set(blockedList)
        var guards = Set<String>()
        var failed: [String] = []
        var conflicts: [String] = []
        var control: String?
        for domain in guardDomains {
            let addresses = Resolver.resolve([domain]).filter { isRoutable($0) && ListsScheduler.isPublicAddress($0) }
            guards.formUnion(addresses)
            let result = checkService(addresses, blocked: banned) { TCPProbe.connect(to: $0, timeout: 3) }
            if let reachable = result.reachable {
                if control == nil { control = reachable }
            } else {
                failed.append(domain)
                conflicts += result.conflicts
            }
        }
        out["guardFailed"] = failed
        out["guardAddresses"] = guards.sorted()
        if let control {
            out["controlAddress"] = control
            out["controlReached"] = true
        }
        if !failed.isEmpty {
            let conflict = !conflicts.isEmpty
            out["verdict"] = conflict ? "overblock" : "inconclusive"
            out["detail"] = conflict
                ? "Среди адресов недоступных сервисов есть IP из правил блокировки Fortress. Проверьте списки."
                : "Не все контрольные сервисы ответили. Совпадений с блокировками Fortress нет. Проверьте сеть и DNS."
            logf("самодиагностика: недоступно сервисов \(failed.count), совпадений с правилами \(conflicts.count)")
            return out
        }
        guard !blockedList.isEmpty else {
            if snapshot.wantsAds > 0 {
                out["verdict"] = "broken"
                out["detail"] = "Адресов собрано \(snapshot.wantsAds), но в ядре их нет — правила блокировки не загружены"
                logf("самодиагностика: broken — таблицы якоря пустые при \(snapshot.wantsAds) адресах в списке")
            } else {
                out["verdict"] = "inconclusive"
                out["detail"] = "Список блокировки пуст: блокировать нечего"
            }
            return out
        }

        // 2. адрес из списка блокировки: соединение обязано сорваться.
        //    Адреса с живым состоянием не годятся: пакет забирает state lookup,
        //    и правило blok не оценивается — тест показал бы «не работает».
        let guardSet = guards
        let live = Set(Pfctl.stateAddresses())
        let candidates = blockedList.filter { isRoutable($0) && ListsScheduler.isPublicAddress($0) && !guardSet.contains($0) && !live.contains($0) }
            .sorted { $0 < $1 }
        guard let target = candidates.first else {
            out["verdict"] = "inconclusive"
            out["detail"] = "Все адреса списка уже имеют соединения — проверить нечего"
            return out
        }
        let before = blockRuleCounters()
        let blockedOpen = TCPProbe.connect(to: target, timeout: 2)
        let after = blockRuleCounters()

        guard let before, let after, before.rules == after.rules,
              after.packets >= before.packets, after.evaluations >= before.evaluations else {
            out["verdict"] = "inconclusive"
            out["detail"] = "Правила изменились или счётчики pf недоступны. Повторите проверку."
            return out
        }
        let droppedDelta = after.packets - before.packets
        let evaluatedDelta = max(0, after.evaluations - before.evaluations)
        out["blockedAddress"] = target
        out["blockedReached"] = blockedOpen
        out["ruleHits"] = droppedDelta
        out["ruleEvaluations"] = evaluatedDelta

        var verdict = "ok"
        var detail = "Заблокированный адрес недоступен, правило сработало"
        if control == nil {
            verdict = "inconclusive"
            detail = "Контрольное соединение не подтверждено"
        } else if blockedOpen {
            verdict = "broken"
            detail = "Адрес из списка блокировки доступен — фильтрация не работает"
        } else if droppedDelta <= 0 {
            verdict = "inconclusive"
            detail = evaluatedDelta > 0
                ? "Правила работают, но пакет не совпал с адресом блокировки"
                : "Пакеты не дошли до правил Fortress: проверка не подтверждена"
        }
        out["verdict"] = verdict
        out["detail"] = detail
        logf("самодиагностика: \(verdict) — \(detail)")
        return out
    }

    // Сервис доступен, если отвечает хотя бы один из его адресов.
    static func checkService(_ addresses: [String], blocked: Set<String>,
                             probe: (String) -> Bool) -> (reachable: String?, conflicts: [String]) {
        let v4 = addresses.filter { !$0.contains(":") }
        let v6 = addresses.filter { $0.contains(":") }
        let candidates = [v4.first, v6.first, v4.dropFirst().first, v6.dropFirst().first].compactMap { $0 }
        if let ip = candidates.first(where: probe) { return (ip, []) }
        return (nil, candidates.filter { blocked.contains($0) })
    }

    // В якоре есть также автоматические таблицы pass для DNS и шлюзов.
    // Берём только получателей исходящих block, включая одиночные IP.
    static func destinations(_ rules: String) -> [String] {
        rules.split(separator: "\n").compactMap { line in
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.first == "block", words.contains("out"),
                  let to = words.firstIndex(of: "to"), to + 1 < words.count else { return nil }
            return String(words[to + 1])
        }
    }

    static func blockAddresses() -> [String]? {
        guard let rules = try? Pfctl.run(["-a", ANCHOR, "-s", "rules"]) else { return nil }
        var ips = Set<String>()
        for destination in destinations(rules.out) {
            if isIPAddress(destination) { ips.insert(destination); continue }
            guard destination.hasPrefix("<"), destination.hasSuffix(">"),
                  let result = try? Pfctl.run(["-a", ANCHOR, "-t", String(destination.dropFirst().dropLast()), "-T", "show"])
            else { return nil }
            let rows = Pfctl.cleanLines(result.out)
            guard rows.allSatisfy(isIPAddress) else { return nil }
            ips.formUnion(rows)
        }
        return ips.sorted()
    }

    /// Счётчики правил блокировки по списку адресов. Правило и его счётчик pf
    /// печатает разными строками, поэтому идём парами: строка правила -> строка
    /// `[...]`. Ошибся здесь — и вся самодиагностика врёт: срабатывания кажутся
    /// нулём, хотя пакеты давно дропаются.
    static func blockRuleCounters() -> (rules: [String], evaluations: Int, packets: Int)? {
        guard let r = try? Pfctl.run(["-a", ANCHOR, "-s", "rules", "-v"]) else { return nil }
        let rules = destinations(r.out)
        guard !rules.isEmpty, r.out.contains("Packets:") else { return nil }
        let counters = parseCounters(r.out, outboundOnly: true)
        return (rules, counters.evaluations, counters.packets)
    }

    static func parseCounters(_ text: String, outboundOnly: Bool = false) -> (evaluations: Int, packets: Int) {
        var evals = 0, packets = 0, waitBlock = false
        for raw in text.split(separator: "\n") {
            let s = String(raw).trimmed
            // Только наши правила со списком адресов. Тотальное `block drop in
            // quick all` тоже дропает, но к фильтрации по списку отношения не
            // имеет. Список pf печатает и как `{ ... }`, и как имя встроенной
            // таблицы `<__automatic_...>` — поэтому ориентируемся не на скобки.
            if s.hasPrefix("block") { waitBlock = !s.contains("quick all") && (!outboundOnly || s.contains(" out ")); continue }
            if s.hasPrefix("pass") { waitBlock = false; continue }
            guard waitBlock, s.contains("Evaluations:") else { continue }
            waitBlock = false
            evals += counter(s, "Evaluations:")
            packets += counter(s, "Packets:")
        }
        return (evals, packets)
    }

    private static func counter(_ s: String, _ label: String) -> Int {
        guard let at = s.range(of: label) else { return 0 }
        let digits = s[at.upperBound...].drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
        return Int(digits) ?? 0
    }


    /// Адрес из вывода pf/резолвера. Разбираются оба семейства: с hex-буквами
    /// IPv6-адрес (2606:4700::1, fe80::1) раньше считался «не адресом», и
    /// самодиагностика теряла все адреса блокировки IPv6, а загрузка сохранённого
    /// списка с диска — молча обрезала его до IPv4.
    static func isIPAddress(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        // Зона (`%en0`) — не часть адреса; вызывающие её снимают сами
        // (`Pfctl.endpointAddress`). Так `fe80::1%en0` не считается адресом.
        guard !s.contains("%") else { return false }
        let host = s
        // Прежняя проверка по алфавиту принимала `1::2::3` и `:::` как адреса.
        if host.contains(":") {
            var addr = in6_addr()
            return inet_pton(AF_INET6, host, &addr) == 1
        }
        if host.split(separator: ".", omittingEmptySubsequences: false).count != 4 { return false }
        var addr = in_addr()
        return inet_pton(AF_INET, host, &addr) == 1
    }

    /// Link-local, адрес с зоной (@%en0) и IPv4-в-IPv6 для проверки не годятся.
    static func isRoutable(_ s: String) -> Bool {
        !s.contains("%") && !s.hasPrefix("169.254.") && !s.hasPrefix("fe80") && !s.hasPrefix("::ffff:")
    }
}

enum TCPProbe {
    /// true — TCP-рукопожатие состоялось за отведённое время.
    static func connect(to host: String, port: UInt16 = 443, timeout: Double) -> Bool {
        let v6 = host.contains(":")
        let fd = Darwin.socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var flags = fcntl(fd, F_GETFL, 0)
        if flags < 0 { flags = 0 }
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc: Int32
        let length: socklen_t
        if v6 {
            var a = sockaddr_in6()
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = in_port_t(port).bigEndian
            guard inet_pton(AF_INET6, host, &a.sin6_addr) == 1 else { return false }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            rc = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
            }
        } else {
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = in_port_t(port).bigEndian
            guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { return false }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
            rc = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
            }
        }
        if rc != 0 && errno != EINPROGRESS { return false }
        if rc == 0 { return true }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let waited = poll(&pfd, 1, Int32(timeout * 1000))
        if waited <= 0 { return false }

        var err = Int32(0)
        var len = socklen_t(MemoryLayout<Int32>.size)
        let g = getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return g == 0 && err == 0
    }
}
