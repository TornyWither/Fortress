import Foundation
import Darwin

/// pfctl может лежать в /sbin или /usr/sbin в зависимости от версии macOS.
private let pfctlPath: String = {
    if FileManager.default.isExecutableFile(atPath: "/sbin/pfctl") { return "/sbin/pfctl" }
    return "/usr/sbin/pfctl"
}()

/// Вывод процесса, который читается на отдельном потоке и забирается после
/// завершения. Один поток — один писатель, поэтому блокировка не нужна:
/// запись заканчивается раньше `group.wait()`.
private final class PipeBox {
    var data = Data()
}

enum Pfctl {
    /// Предел ответа одного вызова: `-s states` на загруженной машине — десятки
    /// мегабайт, и запоминать их целиком незачем.
    static let maxOutputBytes = 32 * 1024 * 1024

    /// Сколько ждать pfctl. Зависший вызов раньше блокировал единственную
    /// очередь движка навсегда: статус, включение и watchdog переставали
    /// отвечать, хотя демон жив.
    static let defaultTimeout: TimeInterval = 20

    static func run(_ args: [String], stdin: String? = nil,
                    timeout: TimeInterval = defaultTimeout) throws -> (out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pfctlPath)
        p.arguments = args

        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = inPipe

        // Читаем stdout и stderr одновременно: последовательное чтение
        // (`readDataToEndOfFile` на stdout, потом на stderr) встаёт намертво,
        // если pfctl успел забить буфер второго пайпа, пока мы ждём EOF первого.
        let outBox = PipeBox(), errBox = PipeBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.data = readLimited(outPipe.fileHandleForReading, limit: maxOutputBytes)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = readLimited(errPipe.fileHandleForReading, limit: maxOutputBytes)
            group.leave()
        }

        do {
            try p.run()
        } catch {
            // Читатели уже висят на пайпах: закрываем концы, иначе потоки
            // останутся заблокированными навсегда.
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            throw error
        }
        // Родительские копии write-концов держали бы пайпы открытыми, и читатели
        // никогда не увидели бы EOF.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        try? inPipe.fileHandleForReading.close()

        let payload = Data((stdin ?? "").utf8)
        if payload.isEmpty {
            try? inPipe.fileHandleForWriting.close()
        } else {
            // Ввод тоже пишем вне вызывающего потока: иначе большой ruleset
            // пишется до начала чтения вывода, и стороны ждут друг друга.
            DispatchQueue.global(qos: .utility).async {
                do { try inPipe.fileHandleForWriting.write(contentsOf: payload) } catch { /* пайп закрыт */ }
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let deadline = Date().addingTimeInterval(max(1, timeout))
        while p.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        var timedOut = false
        if p.isRunning {
            timedOut = true
            p.terminate()
            let killDeadline = Date().addingTimeInterval(1)
            while p.isRunning && Date() < killDeadline { Thread.sleep(forTimeInterval: 0.02) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        _ = group.wait(timeout: .now() + 5)

        let out = String(data: outBox.data, encoding: .utf8) ?? ""
        let err = String(data: errBox.data, encoding: .utf8) ?? ""
        if timedOut {
            throw NSError(domain: "pfctl", code: -1, userInfo: [NSLocalizedDescriptionKey:
                "pfctl \(args.joined(separator: " ")) не ответил за \(Int(timeout)) с"])
        }
        if p.terminationStatus != 0 {
            throw NSError(domain: "pfctl", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: (out + err).trimmed])
        }
        return (out, err)
    }

    /// Чтение до EOF с ограничением памяти: за пределом данные продолжают
    /// вычитываться (иначе процесс встанет на записи), но не запоминаются.
    private static func readLimited(_ handle: FileHandle, limit: Int) -> Data {
        var data = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if data.count < limit {
                data.append(chunk.prefix(limit - data.count))
            }
        }
        try? handle.close()
        return data
    }

    /// Загрузка правил. Таймаут заведомо больше разбора: pf раскрывает каждый
    /// адрес списка `{ … }` в отдельную запись, и 3000 адресов — это ~5–7 с
    /// только на разбор. При коротком таймауте процесс убивался посреди
    /// загрузки, и якорь оставался пустым.
    static func loadRules(anchor: String, text: String,
                          timeout: TimeInterval = 120) throws {
        _ = try run(["-a", anchor, "-f", "-"], stdin: text, timeout: timeout)
    }

    /// Вывод команды без исключения: для диагностических чтений, где «нет ответа»
    /// означает «пусто», а не ошибку.
    static func output(_ args: [String], timeout: TimeInterval = defaultTimeout) -> String {
        (try? run(args, timeout: timeout))?.out ?? ""
    }

    static func flushRules(anchor: String) throws {
        _ = try run(["-a", anchor, "-F", "rules"])
    }

    /// Таблицы якоря по именам. Список адресов внутри правила pf оформляет как
    /// автоматическую таблицу `__automatic_...`, и `-F rules` её не снимает,
    /// поэтому для чистки нужны имена. Короткая форма `-s Tables` печатает только
    /// имена и не различает якоря, поэтому берём `-vv`: там строка
    /// `флаги  имя  якорь`.
    static func tableNames(anchor: String) -> [String] {
        guard let r = try? run(["-a", anchor, "-s", "Tables", "-vv"]) else { return [] }
        return parseTableNames(r.out, anchor: anchor)
    }

    static func parseTableNames(_ text: String, anchor: String) -> [String] {
        var names: [String] = []
        for raw in text.split(separator: "\n") {
            let parts = String(raw).split { $0 == " " || $0 == "\t" }
            guard parts.count == 3, parts[2] == anchor else { continue }
            names.append(String(parts[1]))
        }
        return names
    }

    static func tableAddresses(anchor: String, name: String) -> [String] {
        cleanLines(output(["-a", anchor, "-t", name, "-T", "show"]))
    }

    /// `-F tables` этот pfctl не понимает («Unknown flush modifier»), поэтому
    /// таблицы снимают по именам.
    static func killTables(anchor: String) {
        for name in tableNames(anchor: anchor) {
            _ = try? run(["-a", anchor, "-t", name, "-T", "kill"])
        }
    }

    static func cleanLines(_ text: String) -> [String] {
        text.split(separator: "\n").map { String($0).trimmed }
            .filter { !$0.isEmpty && !$0.hasPrefix("No ALTQ") && !$0.hasPrefix("ALTQ") && !$0.hasPrefix("Error") }
    }

    /// Адреса, по которым уже есть состояния: правило к ним не применяется,
    /// пакет забирает state lookup. Берутся оба семейства — IPv6-эндпоинты
    /// раньше не разбирались (у них порт не отделить по первой точке), и
    /// самодиагностика брала в цели адрес с живым соединением, показывая
    /// «не работает» там, где фильтрация в порядке.
    static func stateAddresses() -> [String] {
        var ips = Set<String>()
        // `ALL  tcp 203.0.113.5:52114 -> 93.184.216.34:443  ESTABLISHED ...`
        // Разбираем все токены строки, а не позиции: pf печатает колонки с
        // кратным числом пробелов, и «третий токен» оказывается словом tcp,
        // а не адресом.
        for line in output(["-s", "states"], timeout: 30).split(separator: "\n") {
            for raw in line.split(separator: " ", omittingEmptySubsequences: true) {
                let token = String(raw)
                if token == "->" || token == "<-" { continue }
                if let ip = endpointAddress(token) { ips.insert(ip) }
            }
        }
        return ips.sorted()
    }

    /// "93.184.216.34:443", "[2001:db8::1]:443", "fe80::1%en0:0" -> адрес без порта и зоны.
    static func endpointAddress(_ token: String) -> String? {
        var s = token
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            s = String(s[s.index(after: s.startIndex)..<close])
        } else {
            // fe80::1%en0:0 — зона идёт до порта, поэтому сначала отрезаем хвост
            // после `%` до последнего двоеточия, а уже потом разбираемся с портом.
            if s.contains("%"), let colon = s.lastIndex(of: ":"), s.contains(":") {
                s = String(s[..<colon])
            }
            if let at = s.firstIndex(of: "%") { s = String(s[..<at]) }
            if s.filter({ $0 == ":" }).count == 1, let colon = s.lastIndex(of: ":") {
                // IPv4 с портом; IPv6 без скобок и без зоны содержит минимум два
                // двоеточия и печатается как есть.
                s = String(s[..<colon])
            }
        }
        return s.isEmpty || !SelfTest.isIPAddress(s) ? nil : s
    }

    /// `-E` включает фильтрацию и увеличивает счётчик ссылок. Токен из вывода
    /// нужен, чтобы позже снять именно свою ссылку (`-X`), а не гасить pf целиком.
    static func enableAndHold() throws -> String {
        let r = try run(["-E"])
        let text = r.out + r.err
        guard let at = text.range(of: "Token : ") else {
            // Пустой токен раньше сохранялся как «держим ссылку»: holdsRef=true
            // без токена, и каждая перезагрузка добавляла ссылку, которую нечем
            // снять. Лучше честная ошибка, чем тихая утечка.
            throw NSError(domain: "pfctl", code: -2, userInfo: [NSLocalizedDescriptionKey:
                "pfctl -E не вернул Token: \((r.out + r.err).trimmed.prefix(160))"])
        }
        let token = String(text[at.upperBound...].prefix(while: { $0.isNumber }))
        guard !token.isEmpty else {
            throw NSError(domain: "pfctl", code: -2, userInfo: [NSLocalizedDescriptionKey:
                "pfctl -E вернул пустой Token"])
        }
        return token
    }

    static func release(token: String) throws { _ = try run(["-X", token]) }

    /// pf выключают извне (`pfctl -d`, другой фаервол, сбой держателя ссылки),
    /// а без активного фильтра якорные правила просто лежат в ядре и ничего не делают.
    static func isEnabled() -> Bool {
        let out = (try? run(["-s", "info"]))?.out ?? ""
        // `pfctl -e` пишет "Status: Enabled", `pfctl -E` — "Status: Active"
        return out.contains("Status: Enabled") || out.contains("Status: Active")
    }

    /// Текст правил якоря. Пустая строка — якоря нет или он пуст.
    static func rulesText(anchor: String) -> String {
        guard let r = try? run(["-a", anchor, "-s", "rules"]) else { return "" }
        return r.out + r.err
    }

    /// Якорь существует в дереве pf ещё до того, как кто-то смонтировал в него
    /// правила, поэтому «защита работает» проверяем по содержимому, а не по списку.
    static func hasRules(text: String) -> Bool {
        text.split(separator: "\n").contains { $0.contains("pass ") || $0.contains("block ") }
    }

    static func hasRules(anchor: String) -> Bool {
        hasRules(text: output(["-a", anchor, "-s", "rules"]))
    }

    /// Есть ли в родительском якоре строка `anchor "com.fortress"`. Искать просто
    /// по `contains` нельзя: `-s rules` родителя печатает и вложенные якоря со
    /// всеми их правилами, а они идут с отступом — так чужая строка со словом
    /// anchor сойдёт за нашу, и демон решит, что монтировать уже нечего.
    static func hasMountRule(_ text: String, leaf: String) -> Bool {
        let needle = "anchor \"\(leaf)\""
        return text.split(separator: "\n", omittingEmptySubsequences: true).contains {
            $0.hasPrefix("anchor") && $0.contains(needle)
        }
    }

    /// Верхнеуровневые правила якоря без вложенных (они печатаются с отступом).
    /// Нужно, чтобы не затереть чужие правила при загрузке mount-строки.
    static func topLevelLines(_ text: String) -> [String] {
        text.split(separator: "\n").map(String.init)
            .filter { !$0.trimmed.isEmpty && !$0.trimmed.hasPrefix("#") }
            .filter { !$0.hasPrefix(" ") && !$0.hasPrefix("\t") }
    }
}

extension String {
    var trimmed: String {
        trimmingCharacters(in: CharacterSet(charactersIn: " \n\r\t"))
    }
}
