import Foundation

/// Соединение с сервером распознавания по unix-сокету (только локально, без сети).
final class SocketConnection {
    private let fd: Int32
    private var buffer = Data()
    private let lock = NSLock()
    private(set) var closed = false

    init?(path: String) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { Darwin.close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { Darwin.close(fd); return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < data.count {
                let n = Darwin.write(fd, base + off, data.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    func sendJSON(_ obj: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        data.append(0x0A)
        return write(data)
    }

    /// Кадр потока: тип (1 байт) + длина (4 байта, big-endian) + данные.
    func sendFrame(_ kind: UInt8, _ payload: Data = Data()) -> Bool {
        var frame = Data([kind])
        var len = UInt32(payload.count).bigEndian
        frame.append(Data(bytes: &len, count: 4))
        frame.append(payload)
        return write(frame)
    }

    /// Таймаут чтения (секунды): read() вернёт ошибку, если данных нет дольше.
    func setReadTimeout(_ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Прочитать всё до закрытия соединения; nil — таймаут или ошибка.
    func readToEnd() -> Data? {
        var out = buffer
        buffer.removeAll()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n == 0 { return out }
            if n < 0 { return nil }
            out.append(contentsOf: chunk[0..<n])
        }
    }

    /// Блокирующее чтение одной строки JSON; nil — соединение закрыто.
    func readJSON() -> [String: Any]? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}

/// Запуск и проверка сервера распознавания (scripts/dictation_server.py в venv GigaAM).
final class ServerManager {
    private var process: Process?
    private(set) var settings: DictationSettings

    init(settings: DictationSettings) { self.settings = settings }

    func update(settings: DictationSettings) { self.settings = settings }

    /// Простой запрос-ответ (ping, quit).
    static func request(_ obj: [String: Any]) -> [String: Any]? {
        guard let c = SocketConnection(path: Paths.socket.path) else { return nil }
        defer { c.close() }
        guard c.sendJSON(obj) else { return nil }
        return c.readJSON()
    }

    var installed: Bool {
        FileManager.default.isExecutableFile(atPath: Paths.python.path)
            && FileManager.default.fileExists(atPath: Paths.server.path)
    }

    /// Сервер запущен с нужной моделью и задержкой? Если запущен с другими — останавливаем.
    private func runningMatches() -> Bool? {
        guard let pong = Self.request(["cmd": "ping"]) else { return nil }
        let same = (pong["model"] as? String) == settings.model && (pong["context_ms"] as? Int) == settings.contextMs
        if !same {
            _ = Self.request(["cmd": "quit"])
            Thread.sleep(forTimeInterval: 0.5)
            return nil
        }
        return true
    }

    /// Гарантирует, что сервер слушает сокет. Блокирует до ~20 с; вызывать не с главного потока.
    func ensureRunning() throws {
        if runningMatches() == true { return }
        guard installed else {
            throw DictationError.message("Нет Python-окружения GigaAM или dictation_server.py — установка: WITH_GIGAAM_V4=1 install.sh")
        }
        try FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Paths.serverLog.path, contents: nil)
        let log = try FileHandle(forWritingTo: Paths.serverLog)
        let p = Process()
        p.executableURL = Paths.python
        p.arguments = [Paths.server.path, "--socket", Paths.socket.path, "--model", settings.model,
                       "--context-ms", String(settings.contextMs), "--device", settings.device]
            + settings.serverMemoryArgs
        p.standardOutput = log
        p.standardError = log
        p.standardInput = FileHandle.nullDevice
        try p.run()
        process = p
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if Self.request(["cmd": "ping"]) != nil { return }
            if !p.isRunning {
                throw DictationError.message("Сервер распознавания завершился при старте — лог: \(Paths.serverLog.path)")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw DictationError.message("Сервер распознавания не ответил за 20 с — лог: \(Paths.serverLog.path)")
    }

    func stop() {
        _ = Self.request(["cmd": "quit"])
        process = nil
    }
}

enum DictationError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let m) = self { return m }
        return nil
    }
}

/// Одна диктовка: поток звука в сервер, черновики и чистовик обратно.
final class DictationSession {
    var onPartial: ((String) -> Void)?
    var onFinal: ((_ text: String, _ audio: Double) -> Void)?
    var onError: ((String) -> Void)?
    var onCancelled: (() -> Void)?

    private let conn: SocketConnection
    private let writeQueue = DispatchQueue(label: "dictation.write")
    private var finished = false

    init(conn: SocketConnection) { self.conn = conn }

    /// Открывает поток. Ответы сервера приходят в колбэки на главном потоке.
    func start(contextMs: Int) -> Bool {
        guard conn.sendJSON(["cmd": "stream", "context_ms": contextMs]) else { return false }
        Thread.detachNewThread { [self] in readLoop() }
        return true
    }

    private func readLoop() {
        while let msg = conn.readJSON() {
            let type = msg["type"] as? String
            DispatchQueue.main.async { [self] in
                switch type {
                case "partial": onPartial?(msg["text"] as? String ?? "")
                case "final":
                    onFinal?(msg["text"] as? String ?? "", msg["audio"] as? Double ?? 0)
                case "cancelled": onCancelled?()
                case "error": onError?(msg["error"] as? String ?? "ошибка сервера")
                default: break
                }
            }
            if type == "final" || type == "cancelled" || type == "error" { break }
        }
        conn.close()
        if !finished {
            DispatchQueue.main.async { [self] in
                if !finished { onError?("Сервер распознавания разорвал соединение") }
            }
        }
    }

    func sendAudio(_ pcm16: Data) {
        writeQueue.async { [conn] in _ = conn.sendFrame(UInt8(ascii: "A"), pcm16) }
    }

    func finish() {
        writeQueue.async { [conn] in _ = conn.sendFrame(UInt8(ascii: "E")) }
    }

    func cancel() {
        writeQueue.async { [conn] in _ = conn.sendFrame(UInt8(ascii: "C")) }
    }

    /// Пометить сессию завершённой (после final/cancelled/error), чтобы обрыв не считался ошибкой.
    func markFinished() { finished = true }
}
