import Foundation
import Darwin
import Security

final class Server {
    private var listenFD: Int32 = -1

    /// Больше 16 одновременных клиентов демону не нужно (GUI открывает один
    /// сокет на команду). Без предела любой admin-процесс мог открыть тысячи
    /// соединений и исчерпать потоки демона.
    private static let maxConnections = 16
    private let connectionSlots = DispatchSemaphore(value: Server.maxConnections)

    func start() {
        if socketIsServed() {
            logf("другой fortressd уже слушает \(SOCKET_PATH) — выходим")
            exit(1)
        }
        unlink(SOCKET_PATH)
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            logf("socket() failed: \(String(cString: strerror(errno)))")
            exit(1)
        }
        setCloseOnExec(listenFD)
        var addr = sockaddr_un()
        memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let off = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
        SOCKET_PATH.withCString { c in
            withUnsafeMutablePointer(to: &addr) { base in
                _ = memcpy(UnsafeMutableRawPointer(base).advanced(by: off), c, strlen(c) + 1)
            }
        }
        let alen = socklen_t(Int32(off) + Int32(SOCKET_PATH.utf8.count) + 1)
        let bindRes = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, alen) }
        }
        guard bindRes == 0 else {
            logf("bind(\(SOCKET_PATH)) failed: \(String(cString: strerror(errno)))")
            exit(1)
        }
        chmod(SOCKET_PATH, 0o770)
        chown(SOCKET_PATH, 0, Server.adminGid)
        listen(listenFD, 8)
        logf("socket listening on \(SOCKET_PATH)")

        Thread.detachNewThread { [self] in
            while true {
                // Слот берём до accept: так очередь соединений не растёт, а
                // лишние клиенты ждут в backlog, а не плодят потоки.
                connectionSlots.wait()
                let fd = accept(listenFD, nil, nil)
                if fd < 0 {
                    connectionSlots.signal()
                    usleep(100_000)
                    continue
                }
                Thread.detachNewThread { [self] in
                    defer { connectionSlots.signal() }
                    handle(fd: fd)
                }
            }
        }

        // автообновление списка адресов каждые 6 часов. Таймер живёт в главном
        // цикле демона, поэтому он только запускает пересборку — резолв тысяч
        // доменов внутри main runloop означал бы, что демон молчит часами.
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            Engine.shared.rebuildAds()
        }
        ListsScheduler.shared.scheduleIfNeeded()
        RunLoop.main.run()
    }

    /// Живой демон на этом пути? `unlink` без проверки удалял сокет работающего
    /// процесса (например, при ручном запуске второй копии).
    private func socketIsServed() -> Bool {
        var addr = sockaddr_un()
        memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let off = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
        SOCKET_PATH.withCString { c in
            withUnsafeMutablePointer(to: &addr) { base in
                _ = memcpy(UnsafeMutableRawPointer(base).advanced(by: off), c, strlen(c) + 1)
            }
        }
        let alen = socklen_t(Int32(off) + Int32(SOCKET_PATH.utf8.count) + 1)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, alen) }
        } == 0
    }

    /// Минимум секунд между двумя командами, меняющими состояние демона,
    /// от одного и того же процесса. Защита от спама enable/disable/setLists
    /// и постоянной перезагрузки правил в ядре.
    private let mutateMinInterval: TimeInterval = 1.0

    /// Время последней мутирующей команды по pid процесса-пира.
    private var lastMutateAt: [pid_t: Date] = [:]
    private let mutateLock = NSLock()

    private func handle(fd: Int32) {
        defer { close(fd) }
        setCloseOnExec(fd)
        noSigPipe(fd)
        // Клиент, переставший читать ответ, не должен держать поток вечно.
        var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout,
                   socklen_t(MemoryLayout<timeval>.size))
        // Молчаливый клиент не должен держать поток демона вечно.
        var recvTimeout = timeval(tv_sec: 90, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout,
                   socklen_t(MemoryLayout<timeval>.size))

        guard let cred = peerCredentials(fd), isAllowed(cred: cred) else {
            _ = writeAll(fd, json(["ok": false, "error": "нет доступа"]))
            return
        }
        // xucred на macOS не содержит pid — берем его отдельно через LOCAL_PEERPID.
        var peerPid: pid_t = 0
        var peerPidLen = socklen_t(MemoryLayout<pid_t>.size)
        if getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPid, &peerPidLen) != 0 {
            peerPid = 0
        }
        let pid = peerPid
        // root управляет машиной и так; остальным (группа admin) разрешаем только
        // подписанный код Fortress. Раньше здесь проверялось «есть любая подпись»,
        // причём ошибка csops считалась успехом — то есть проверки не было.
        if cred.cr_uid != 0 {
            switch fortIdentity(pid: pid) {
            case .expected:
                break
            case .foreign(let identifier):
                logf("отклоняю подключение pid=\(pid): подпись \(identifier), "
                    + "ожидается com.dmitry.fortress.app")
                _ = writeAll(fd, json(["ok": false, "error": "чужой код"]))
                return
            case .unknown:
                // API подписи может быть недоступен (sandbox, нестандартная сборка).
                // Тогда границей остаётся группа admin — и это честно записано.
                logf("pid=\(pid): подпись проверить не удалось — полагаюсь на группу admin")
            }
        }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.subdata(in: buf.startIndex..<nl)
                buf.removeSubrange(buf.startIndex...nl)
                var out: Data
                if isMutatingCommand(line) {
                    // Rate limit: не даём одному процессу хлестать демон
                    // командами, которые перезаписывают правила в ядре.
                    if !checkRateLimit(pid: pid) {
                        out = json(["ok": false, "error": "слишком частые команды, подождите"])
                    } else {
                        out = dispatch(line)
                    }
                } else {
                    out = dispatch(line)
                }
                out.append(0x0A)
                if !writeAll(fd, out) { return }
            }
            if buf.count > 1_000_000 { break }
        }
    }

    /// SOCK_STREAM плюс закрытый клиент = SIGPIPE и смерть демона. Игнорируем
    /// сигнал на уровне сокета, а EPIPE обрабатываем как обычную ошибку записи.
    private func noSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private func setCloseOnExec(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    /// Учётные данные процесса-пира через LOCAL_PEERCRED.
    private func peerCredentials(_ fd: Int32) -> xucred? {
        var cred = xucred()
        var len = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &len) == 0,
              cred.cr_version == 0 /* XUCRED_VERSION */ else { return nil }
        return cred
    }

    /// Права на команду: root или член группы admin.
    private func isAllowed(cred: xucred) -> Bool {
        if cred.cr_uid == 0 { return true }
        var c = cred
        let groups = withUnsafeMutablePointer(to: &c.cr_groups) {
            UnsafeBufferPointer(start: UnsafeRawPointer($0).assumingMemoryBound(to: gid_t.self),
                                count: Int(max(0, min(Int(NGROUPS), Int(c.cr_ngroups)))))
        }
        if groups.contains(Server.adminGid) { return true }
        return userGroups(cred.cr_uid).contains(Server.adminGid)
    }

    /// Команда меняет состояние демона (правила, профиль, списки и т.п.).
    /// `reportSsid` сюда намеренно не входит: она приходит от GUI при каждой
    /// смене сети, стоит копейки, а rate-limit мог её потерять — и профиль
    /// новой сети не применялся вовсе.
    private func isMutatingCommand(_ line: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let cmd = obj["cmd"] as? String else { return false }
        switch cmd {
        case "enable", "disable", "setProfile", "setNetworkProfile",
             "forgetNetwork", "trustNetwork", "setUnknownProfile", "setAutoUpdate",
             "setLists", "setBlockAds", "ensurePf":
            return true
        case "blacklist":
            let action = (obj["action"] as? String) ?? ""
            return action == "add" || action == "remove" || action == "refresh"
        default:
            return false
        }
    }

    /// Возвращает false, если команда от данного pid слишком частая;
    /// иначе записывает время и возвращает true.
    private func checkRateLimit(pid: pid_t) -> Bool {
        mutateLock.lock()
        defer { mutateLock.unlock() }
        let now = Date()
        if let last = lastMutateAt[pid],
           now.timeIntervalSince(last) < mutateMinInterval {
            return false
        }
        lastMutateAt[pid] = now
        // Словарь не должен расти бесконечно: pid'ы приходят и уходят.
        if lastMutateAt.count > 512 {
            let cutoff = now.addingTimeInterval(-60)
            lastMutateAt = lastMutateAt.filter { $0.value > cutoff }
        }
        return true
    }

    /// `send` на SOCK_STREAM обязан доставить всё: при короткой записи GUI
    /// недочитывает ответ, не находит перевода строки и показывает «демон не
    /// отвечает», хотя демон ответ полностью отдал.
    @discardableResult
    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < data.count {
                let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    static let adminGid: gid_t = {
        if let g = getgrnam("admin") { return g.pointee.gr_gid }
        return 80
    }()

    /// Группы пользователя по его uid (для имени пришлось бы тащить dscl).
    private func userGroups(_ uid: uid_t) -> [gid_t] {
        guard let pw = getpwuid(uid) else { return [] }
        var count: Int32 = 0
        _ = getgrouplist(pw.pointee.pw_name, Int32(pw.pointee.pw_gid), nil, &count)
        guard count > 0 else { return [] }
        var groups = [Int32](repeating: 0, count: Int(count))
        var n = count
        _ = getgrouplist(pw.pointee.pw_name, Int32(pw.pointee.pw_gid), &groups, &n)
        return groups.prefix(max(0, min(Int(n), Int(count)))).map { gid_t($0) }
    }

    private func dispatch(_ line: Data) -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            return json(["ok": false, "error": "плохой запрос"])
        }
        let e = Engine.shared
        switch cmd {
        case "status":
            // Всё, включая pfEnabled, берётся из кэшированного снимка: раньше
            // здесь запускался лишний pfctl в обход кэша на каждый опрос.
            return json(e.statusJSONCached())
        case "enable":
            return runOnEngine { try e.enable() }
        case "disable":
            return runOnEngine { try e.disable() }
        case "setProfile":
            let p = (obj["profile"] as? String) ?? ""
            return runOnEngine { try e.setProfile(p) }
        case "setNetworkProfile":
            let s = (obj["ssid"] as? String) ?? ""
            let p = obj["profile"] as? String
            return runOnEngine { try e.setNetworkProfile(ssid: s, profile: p) }
        case "reportSsid":
            let s = (obj["ssid"] as? String) ?? ""
            return runOnEngine { try e.reportSsid(s) }
        case "ensurePf":
            e.ensurePf()
            return json(["ok": true])
        case "selftest":
            // Снимок состояния берётся в очереди движка, а сами проверки идут
            // вне неё: несколько TCP-проб на десятки секунд не должны блокировать
            // статус и команды пользователя.
            return json(SelfTest.run(snapshot: e.stateSnapshot()))
        case "forgetNetwork":
            let s = (obj["ssid"] as? String) ?? ""
            return runOnEngine { try e.forgetNetwork(s) }
        case "trustNetwork":
            let s = (obj["ssid"] as? String) ?? ""
            return runOnEngine { try e.trustNetwork(s, profile: obj["profile"] as? String) }
        case "setUnknownProfile":
            let p = (obj["profile"] as? String) ?? ""
            return runOnEngine { try e.setUnknownProfile(p) }
        case "setAutoUpdate":
            let on = (obj["autoUpdate"] as? Bool) ?? false
            return runOnEngine { try e.setAutoUpdate(on) }
        case "setLists":
            let raw = (obj["lists"] as? [String]) ?? []
            let urls = raw.filter { ListsScheduler.isAllowedURL($0) }
            return runOnEngine { try e.setLists(urls) }
        case "setBlockAds":
            let on = (obj["blockAds"] as? Bool) ?? false
            return runOnEngine {
                try e.setBlockAds(on)
                // Пересборка сама уходит в фоновый поток и не держит очередь.
                if on { e.rebuildAds() }
            }
        case "blacklist":
            let action = (obj["action"] as? String) ?? ""
            switch action {
            case "add":
                let list = (obj["domains"] as? [String]) ?? []
                return runOnEngine { try e.addDomains(list) }
            case "remove":
                let d = (obj["domain"] as? String) ?? ""
                return runOnEngine { try e.removeDomain(d) }
            case "refresh":
                // Активная блокировка: сначала загрузка, а сборку адресов затеет
                // ListsScheduler по окончании — с теми доменами, что реально пришли.
                // Неактивная: пересобираем сразу по тому, что есть.
                if e.stateSnapshot().blockingActive {
                    ListsScheduler.shared.fetchNow()
                } else {
                    e.rebuildAds()
                }
                return json(["ok": true, "queued": true])
            default:
                return json(["ok": false, "error": "неизвестное действие"])
            }
        case "states":
            guard let snapshot = try? Pfctl.run(["-s", "states"], timeout: 9) else {
                return json(["ok": false, "error": "Снимок соединений недоступен"])
            }
            let all = Pfctl.cleanLines(snapshot.out)
            // Выборка ограничена: states на активной машине — десятки тысяч
            // строк, а весь ответ уходит в GUI целиком и через JSON.
            let sample = all.prefix(200).map { String($0.prefix(200)) }
            return json(["ok": true, "total": all.count, "sample": Array(sample)])
        case "ping":
            return json(["ok": true, "pong": true])
        case "dumpAnchor":
            let a = (obj["anchor"] as? String) == SUBANCHOR ? SUBANCHOR : ANCHOR
            let r = try? Pfctl.run(["-a", a, "-s", "rules"])
            return json(["ok": true, "lines": (r?.out ?? "").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("No ALTQ") && !$0.hasPrefix("ALTQ") }])
        default:
            return json(["ok": false, "error": "неизвестная команда: \(cmd)"])
        }
    }

    /// Работа движка идёт в единственной последовательной очереди (см. Engine):
    /// два параллельных `apply()` перезаписывали бы одни и те же правила, а
    /// `config` из двух потоков расходился бы с тем, что реально в ядре.
    /// Ожидание увеличено: включение блокировки рекламы может ждать резолв
    /// списков, и оно должно отчитаться ответом, а не «таймаут».
    private func runOnEngine(_ body: @escaping () throws -> Void) -> Data {
        let sem = DispatchSemaphore(value: 0)
        let box = ReplyBox(json(["ok": true]))
        Engine.shared.async {
            do {
                try body()
            } catch {
                box.reply = self.json(["ok": false, "error": "\(error)"])
            }
            sem.signal()
        }
        if sem.wait(timeout: .now() + 120) == .timedOut {
            // Работу не отменяем: она всё равно дойдёт до конца, просто уже
            // без адресата. Поэтому движок после таймаута сам сбросит кэш.
            return json(["ok": false, "error": "таймаут"])
        }
        return box.reply
    }

    private enum PeerCode {
        case expected
        case foreign(String)
        case unknown
    }

    /// Проверка, что клиент — подписанный код Fortress, а не произвольный
    /// процесс администратора. Требование — только идентификатор: сборки
    /// подписываются ad-hoc, привязка к Team ID появится вместе с Developer ID.
    private func fortIdentity(pid: pid_t) -> PeerCode {
        guard pid > 0 else { return .unknown }
        var code: SecCode?
        let attrs: [CFString: Any] = [kSecGuestAttributePid: pid]
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &code) == errSecSuccess,
              let code else { return .unknown }

        var requirement: SecRequirement?
        let text = "identifier \"com.dmitry.fortress.app\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return .unknown }
        if SecCodeCheckValidity(code, [], requirement) == errSecSuccess { return .expected }

        var staticCode: SecStaticCode?
        var info: CFDictionary?
        if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
           let staticCode,
           SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
           let dict = info as? [String: Any],
           let ident = dict[kSecCodeInfoIdentifier as String] as? String {
            return .foreign(ident)
        }
        return .unknown
    }

    private final class ReplyBox {
        var reply: Data
        init(_ reply: Data) { self.reply = reply }
    }

    private func json(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{\"ok\":false}".utf8)
    }
}
