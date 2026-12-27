import Foundation
import CommonCrypto
import Security
import Darwin

/// Целостность конфига. Раньше подпись лежала отдельным файлом `config.json.sha256`,
/// а ключ выводился из `kern.uuid` — публичной строки, которую читает любой процесс.
/// Теперь HMAC лежит в самом конфиге (одна атомарная запись вместо пары файлов),
/// а ключ — случайные 32 байта в root-only файле `integrity.key`.
///
/// Это защита от случайной порчи и от подмены конфига процессом без root, а не от
/// root: кто может писать в каталог демона, тот может переписать и ключ.
enum ConfigIntegrity {
    static let keyPath = APP_DIR + "/integrity.key"
    private static var cachedKey: [UInt8]?

    static func hmac(_ data: Data) -> Data {
        hmac(data, key: key())
    }

    static func hmac(_ data: Data, key: [UInt8]) -> Data {
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { body in
            CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), key, key.count,
                   body.baseAddress, body.count, &mac)
        }
        return Data(mac)
    }

    /// Подставить ключ явно (тесты). Боевой код ключ не подменяет.
    static func useKey(_ key: [UInt8]) { cachedKey = key }
    static func resetKey() { cachedKey = nil }

    private static func key() -> [UInt8] {
        if let cachedKey { return cachedKey }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: keyPath)), data.count == 32 {
            let bytes = Array(data)
            cachedKey = bytes
            return bytes
        }
        var fresh = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, fresh.count, &fresh) == errSecSuccess {
            try? Data(fresh).write(to: URL(fileURLWithPath: keyPath), options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: keyPath)
            cachedKey = fresh
            return fresh
        }
        // Крайний случай: ключ создать не удалось. Детерминированный ключ по
        // machine UUID хуже случайного, но не превращает каждый запуск в сброс
        // настроек (как было бы с новым случайным ключом на каждый вызов).
        let seed = Data(("fortress-config-v2" + machineUUID()).utf8)
        let derived = Array(hmac(seed, key: Array(repeating: 0x5A, count: 32)))
        cachedKey = derived
        return derived
    }

    private static func machineUUID() -> String {
        var uuid = [CChar](repeating: 0, count: 64)
        var size = uuid.count
        guard sysctlbyname("kern.uuid", &uuid, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: uuid)
    }
}

private extension Data {
    var hexEncoded: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

struct Config: Codable {
    var enabled: Bool = false
    var baseProfile: String = "trusted"       // профиль по умолчанию (ручной выбор)
    var blockAds: Bool = false
    var domains: [String] = []
    var holdsRef: Bool = false                // мы держим ссылку -E на pf
    var pfToken: String?                      // токен ссылки, чтобы снять её через -X
    var autoUpdate: Bool = true               // автозагрузка внешних списков
    var lists: [String] = []                  // URL списков блокировки (hosts/AdGuard)
    var networkProfiles: [String: String] = [:] // ssid -> профиль
    var knownNetworks: [String] = []            // сети, которым доверяем по умолчанию
    var unknownProfile: String = "strict"       // профиль для незнакомых сетей
    var lastSSID: String = ""
    /// HMAC канонического JSON без этого поля. Хранится в том же файле, поэтому
    /// запись конфига атомарна: пары «конфиг + подпись» больше нет.
    var hmac: String?

    /// Профиль, фактически применяемый сейчас:
    /// явно привязанная сеть -> её профиль; доверенная -> базовый; остальное -> профиль незнакомых.
    /// Пустой SSID — связи нет, трафик не идёт, поэтому базовый профиль безразличен.
    /// Проводная сеть приходит от GUI под псевдонимом и попадает в «незнакомые».
    var appliedProfile: String {
        if lastSSID.isEmpty { return baseProfile }
        if let p = networkProfiles[lastSSID] { return p }
        if knownNetworks.contains(lastSSID) { return baseProfile }
        return unknownProfile
    }

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, baseProfile, blockAds, domains, holdsRef, pfToken, autoUpdate,
             lists, networkProfiles, knownNetworks, unknownProfile, lastSSID, hmac
    }

    /// Все поля читаем через decodeIfPresent: конфиг, записанный предыдущей версией,
    /// обязан распаковываться целиком. Обязательное поле уронилось бы в catch, и
    /// load() молча вернул бы дефолты — то есть сброс настроек пользователя.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        baseProfile = try c.decodeIfPresent(String.self, forKey: .baseProfile) ?? "trusted"
        blockAds = try c.decodeIfPresent(Bool.self, forKey: .blockAds) ?? false
        domains = try c.decodeIfPresent([String].self, forKey: .domains) ?? []
        holdsRef = try c.decodeIfPresent(Bool.self, forKey: .holdsRef) ?? false
        pfToken = try c.decodeIfPresent(String.self, forKey: .pfToken)
        autoUpdate = try c.decodeIfPresent(Bool.self, forKey: .autoUpdate) ?? true
        lists = try c.decodeIfPresent([String].self, forKey: .lists) ?? []
        networkProfiles = try c.decodeIfPresent([String: String].self, forKey: .networkProfiles) ?? [:]
        knownNetworks = try c.decodeIfPresent([String].self, forKey: .knownNetworks) ?? []
        unknownProfile = try c.decodeIfPresent(String.self, forKey: .unknownProfile) ?? "strict"
        lastSSID = try c.decodeIfPresent(String.self, forKey: .lastSSID) ?? ""
        hmac = try c.decodeIfPresent(String.self, forKey: .hmac)
    }

    static func load() -> Config {
        load(from: URL(fileURLWithPath: CONFIG_PATH))
    }

    /// Загрузка из произвольного пути (тесты). Логика:
    /// 1. файла нет — дефолты;
    /// 2. HMAC нет — конфиг прошлой версии, принимаем и переподписываем;
    /// 3. HMAC не сошёлся — копируем файл в `.corrupt`, работаем на дефолтах.
    static func load(from url: URL) -> Config {
        guard let data = try? Data(contentsOf: url) else { return Config() }
        guard let decoded = try? JSONDecoder().decode(Config.self, from: data) else {
            backupCorrupt(url, reason: "не разбирается как конфиг")
            return Config()
        }
        guard let sig = decoded.hmac else {
            // Конфиг прошлой версии. Заодно переносим поле `profile` из совсем
            // старого формата: раньше эта ветка была недостижима, потому что
            // отсутствие подписи отбрасывало конфиг целиком.
            var migrated = decoded
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["baseProfile"] == nil,
               let legacyProfile = obj["profile"] as? String,
               ["trusted", "standard", "strict"].contains(legacyProfile) {
                migrated.baseProfile = legacyProfile
            }
            logf("конфиг без подписи — переносим в новый формат")
            migrated.save(to: url)
            return migrated
        }
        var body = decoded
        body.hmac = nil
        guard let payload = try? encoder().encode(body),
              ConfigIntegrity.hmac(payload).hexEncoded == sig else {
            backupCorrupt(url, reason: "подпись не сошлась")
            return Config()
        }
        return decoded
    }

    func save() {
        save(to: URL(fileURLWithPath: CONFIG_PATH))
    }

    /// Атомарная запись одного файла: данные и HMAC не могут разъехаться,
    /// как было с `config.json` + `config.json.sha256`.
    func save(to url: URL) {
        var body = self
        body.hmac = nil
        guard let payload = try? Config.encoder().encode(body) else {
            logf("конфиг не сериализуется — не сохраняю")
            return
        }
        var signed = body
        signed.hmac = ConfigIntegrity.hmac(payload).hexEncoded
        guard let data = try? Config.encoder().encode(signed) else {
            logf("конфиг не сериализуется — не сохраняю")
            return
        }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: url.path)
            // Артефакт прошлой версии: подпись теперь внутри конфига.
            try? FileManager.default.removeItem(atPath: url.path + ".sha256")
        } catch {
            logf("не удалось сохранить конфиг: \(error)")
        }
    }

    private static func backupCorrupt(_ url: URL, reason: String) {
        let backup = url.path + ".corrupt"
        try? FileManager.default.removeItem(atPath: backup)
        try? FileManager.default.copyItem(atPath: url.path, toPath: backup)
        logf("конфиг отклонён (\(reason)); копия: \(backup)")
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        // .sortedKeys делает байты каноническими: HMAC считается по тем же
        // байтам, что потом проверяются, независимо от порядка словарей.
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

func logf(_ msg: String) {
    let line = "\(Date()) \(msg)\n"
    // Один FileHandle из нескольких очередей: записи могут перемешиваться
    // посреди строки, поэтому журнал сериализуем отдельной очередью.
    LogSink.shared.write(line)
}

/// Последовательная запись в журнал с простой ротацией по размеру.
final class LogSink {
    static let shared = LogSink()
    private let queue = DispatchQueue(label: "fortress.log")
    private var handle: FileHandle?
    private var bytes: UInt64 = 0
    /// Один файл журнала не должен расти десятилетиями: держим ~10 МБ + один
    /// архив. Раньше `fortressd.log` и `fortressd.stderr.log` росли без предела.
    private static let maxBytes: UInt64 = 10 * 1024 * 1024

    private init() {
        (handle, bytes) = LogSink.openLog()
    }

    private static func openLog() -> (FileHandle?, UInt64) {
        if !FileManager.default.fileExists(atPath: LOG_PATH) {
            FileManager.default.createFile(atPath: LOG_PATH, contents: nil,
                                           attributes: [.posixPermissions: 0o600])
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: LOG_PATH)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: LOG_PATH))
        // Без перехода в конец запись идёт с нулевого смещения и новый журнал
        // затирает хвост старого — вразнобой читаешь две разные жизни демона.
        h?.seekToEndOfFile()
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: LOG_PATH)
        return (h, size)
    }

    private func rotateIfNeeded() {
        guard bytes >= LogSink.maxBytes else { return }
        try? handle?.close()
        let old = LOG_PATH + ".1"
        try? FileManager.default.removeItem(atPath: old)
        try? FileManager.default.moveItem(atPath: LOG_PATH, toPath: old)
        FileManager.default.createFile(atPath: LOG_PATH, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: LOG_PATH))
        bytes = 0
    }

    func write(_ line: String) {
        let data = Data(line.utf8)
        queue.async {
            if self.handle == nil {
                let (h, size) = LogSink.openLog()
                self.handle = h
                self.bytes = size
            }
            self.rotateIfNeeded()
            self.handle?.write(data)
            self.bytes += UInt64(data.count)
            // Под launchd stderr — это файл `fortressd.stderr.log`: дублировать
            // туда каждую строку значит растить второй журнал без предела.
            // В терминале (отладка) stderr остаётся полезным.
            if isatty(STDERR_FILENO) != 0 {
                FileHandle.standardError.write(data)
            }
        }
    }
}

extension JSONEncoder {
    /// Новый кодировщик на каждый вызов: общий `JSONEncoder` не потокобезопасен.
    static var pretty: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}
