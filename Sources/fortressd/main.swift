import Foundation
import Darwin

// Клиент, закрывший сокет раньше ответа, не должен убивать демон сигналом
// SIGPIPE: `send` в мёртвый сокет — это ошибка записи (EPIPE), а не повод
// завершить процесс. Причина падений в прошлом — ровно этот сигнал.
signal(SIGPIPE, SIG_IGN)

if geteuid() != 0 {
    FileHandle.standardError.write("fortressd должен запускаться от root\n".data(using: .utf8)!)
    exit(1)
}

// Каталог 0750 root:admin: GUI (группа admin) должен проходить к сокету,
// остальные пользователи — нет. Файлы внутри создаются с 0600.
do {
    try FileManager.default.createDirectory(
        atPath: APP_DIR, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o750])
    try? FileManager.default.setAttributes(
        [.posixPermissions: 0o750, .ownerAccountID: 0,
         .groupOwnerAccountID: Int(Server.adminGid)],
        ofItemAtPath: APP_DIR)
} catch {
    FileHandle.standardError.write("не удалось создать \(APP_DIR): \(error)\n".data(using: .utf8)!)
    exit(1)
}

logf("fortressd starting, pid=\(getpid())")

let e = Engine.shared
e.ensureDefaultLists()
if e.config.enabled {
    // применяем сохранённый профиль при загрузке системы — «включил и забыл»
    do { try e.applyNow() } catch { logf("boot apply failed: \(error)") }
    // Сохраняем полный набор до завершения загрузки вместо замены одним seed.
    if e.adsAddresses.isEmpty || !e.config.autoUpdate || e.config.lists.isEmpty {
        e.rebuildAds()
    }
}

// раз в минуту убеждаемся, что фильтрация действительно работает
let pfWatchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
pfWatchdog.schedule(deadline: .now() + 15, repeating: 60)
pfWatchdog.setEventHandler { e.ensurePf() }
pfWatchdog.resume()

Server().start()
