import Foundation
import Darwin

/// Простейший клиент Unix-сокета fortressd: один запрос — один ответ (JSON-строка).
final class FortressClient: @unchecked Sendable {
    static let socketPath = "/Library/Application Support/Fortress/fortress.sock"
    /// Путь к бинарнику демона в системе: демон считается установленным,
    /// когда этот файл на месте, независимо от того, запущен он прямо сейчас
    /// или нет (живой сокет говорит о запуске, а не об установке).
    static let daemonPath = "/usr/local/libexec/fortressd"

    func request(_ obj: [String: Any], timeout: TimeInterval = 30) -> [String: Any]? {
        var line = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        line.append(0x0A)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Закрытый демоном сокет не должен убивать GUI сигналом SIGPIPE.
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let off = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
        Self.socketPath.withCString { c in
            withUnsafeMutablePointer(to: &addr) { base in
                _ = memcpy(UnsafeMutableRawPointer(base).advanced(by: off), c, strlen(c) + 1)
            }
        }
        let alen = socklen_t(Int32(off) + Int32(Self.socketPath.utf8.count) + 1)
        // Блокирующий connect к AF_UNIX не ограничен таймаутом: если демон
        // переполнил backlog, GUI зависал навсегда. Делаем его неблокирующим
        // и ждём готовности через poll с общим дедлайном.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let conn = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, alen)
            }
        }
        if conn != 0 {
            guard errno == EINPROGRESS else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return nil }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { return nil }
        }
        _ = fcntl(fd, F_SETFL, flags)

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard writeAll(fd, line) else { return nil }

        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let maxResponse = 4 * 1024 * 1024
        while true {
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if buf.contains(0x0A) { break }
            // Контракт «одна строка ответа» не должен превращаться в рост памяти.
            if buf.count > maxResponse { return nil }
        }
        guard let nl = buf.firstIndex(of: 0x0A) else { return nil }
        return try? JSONSerialization.jsonObject(with: buf.subdata(in: 0..<nl)) as? [String: Any]
    }

    /// `send` на SOCK_STREAM не гарантирует доставку всего за один вызов —
    /// пишем циклом до полного `send`, иначе короткая запись обрежет JSON и
    /// клиент получит «демон не отвечает» вместо корректного ответа.
    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        data.withUnsafeBytes { raw in
            while sent < data.count {
                let n = send(fd, raw.baseAddress!.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
        return sent == data.count
    }
}
