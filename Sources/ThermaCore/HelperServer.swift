import Foundation

public enum HelperServerError: Error, CustomStringConvertible, Sendable {
    case pathTooLong(String)
    case notASocket(String)
    case alreadyRunning
    case syscall(String, Int32)
    public var description: String {
        switch self {
        case .pathTooLong(let p): return "socket path too long: \(p)"
        case .notASocket(let p): return "refusing to unlink non-socket path: \(p)"
        case .alreadyRunning: return "server is already running"
        case .syscall(let what, let e): return "\(what) failed: \(String(cString: strerror(e)))"
        }
    }
}

/// Decides whether a connecting peer (by effective uid, from `getpeereid`) may use the helper.
public typealias PeerCheck = @Sendable (_ uid: uid_t) -> Bool

public enum PeerPolicy {
    /// uid of the user logged in at the console (owner of /dev/console), if any.
    public static func consoleUID() -> uid_t? {
        var st = stat()
        guard stat("/dev/console", &st) == 0 else { return nil }
        return st.st_uid
    }

    /// Default policy: root or the current console user. Evaluated per connection, so fast user switching works.
    public static let rootOrConsoleUser: PeerCheck = { uid in
        uid == 0 || (PeerPolicy.consoleUID().map { $0 == uid } ?? false)
    }

    public static func only(_ uids: Set<uid_t>) -> PeerCheck { { uids.contains($0) } }
}

/// Unix-domain-socket server for the helper. Pure POSIX; works without root on a temp path.
///
/// Socket file mode defaults to 0666 on purpose: the app runs as the (non-root, arbitrary-group) console user and
/// must be able to `connect()`. Access control is therefore NOT done with file permissions but with the peer
/// credentials of every accepted connection (`getpeereid`): only root and the console user are served, others are
/// closed before they take a client slot. Reachable actions are additionally limited to "fans to a speed within
/// [Mn, Mx]" or "back to auto", the key whitelist, and a dead-man watchdog. Pass a stricter `mode` to restrict further.
public final class HelperServer: @unchecked Sendable {
    public let path: String
    private let mode: mode_t
    private let peerCheck: PeerCheck
    private let controller: FanController
    private let tickInterval: TimeInterval
    private let clientIdleTimeout: TimeInterval
    private let maxClients = 8
    private let log: @Sendable (String) -> Void

    private let lock = NSLock()
    private var running = false
    private var listenFD: Int32 = -1
    private var clients = 0

    public init(
        path: String = HelperProtocol.defaultSocketPath,
        mode: mode_t = 0o666,
        peerCheck: @escaping PeerCheck = PeerPolicy.rootOrConsoleUser,
        controller: FanController,
        tickInterval: TimeInterval = 0.25,
        clientIdleTimeout: TimeInterval? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.path = path
        self.mode = mode
        self.peerCheck = peerCheck
        self.controller = controller
        self.tickInterval = tickInterval
        self.clientIdleTimeout = clientIdleTimeout ?? max(controller.watchdogTimeout * 2, 15)
        self.log = log
    }

    public func start() throws {
        lock.lock()
        guard !running else {
            lock.unlock()
            throw HelperServerError.alreadyRunning
        }
        running = true
        lock.unlock()

        var started = false
        defer {
            if !started {
                lock.lock(); running = false; lock.unlock()
            }
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < cap else { throw HelperServerError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
            raw[pathBytes.count] = 0
        }

        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw HelperServerError.notASocket(path)
            }
            guard unlink(path) == 0 else {
                throw HelperServerError.syscall("unlink", errno)
            }
        } else if errno != ENOENT {
            throw HelperServerError.syscall("lstat", errno)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperServerError.syscall("socket", errno) }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else { let e = errno; close(fd); throw HelperServerError.syscall("bind", e) }
        guard chmod(path, mode) == 0 else {
            let e = errno
            close(fd)
            unlink(path)
            throw HelperServerError.syscall("chmod", e)
        }
        guard listen(fd, 16) == 0 else {
            let e = errno
            close(fd)
            unlink(path)
            throw HelperServerError.syscall("listen", e)
        }

        lock.lock(); listenFD = fd; lock.unlock()
        started = true

        Thread.detachNewThread { [self] in acceptLoop(fd) }
        Thread.detachNewThread { [self] in
            while isRunning {
                controller.tick()
                Thread.sleep(forTimeInterval: tickInterval)
            }
        }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    public func stop() {
        lock.lock()
        let was = running
        running = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        guard was else { return }
        if fd >= 0 { close(fd) }
        unlink(path)
    }

    private func acceptLoop(_ fd: Int32) {
        while isRunning {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, 200)
            if r < 0 {
                if errno == EINTR { continue }
                break
            }
            guard r > 0 else { continue }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { break }
            let c = accept(fd, nil, nil)
            guard c >= 0 else { continue }
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(c, &peerUID, &peerGID) == 0, peerCheck(peerUID) else {
                log("rejected connection from uid \(peerUID)")
                close(c)
                continue
            }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var sndTimeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

            lock.lock()
            let acceptClient = clients < maxClients
            if acceptClient { clients += 1 }
            lock.unlock()
            guard acceptClient else { close(c); continue }

            controller.connectionOpened()
            Thread.detachNewThread { [self] in
                serve(c)
                close(c)
                lock.lock(); clients -= 1; lock.unlock()
                controller.connectionClosed()
            }
        }
    }

    private func serve(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        var lastLineTime = MonotonicClock.now()
        let pollMs = Int32(min(200.0, max(10.0, clientIdleTimeout * 250.0)))
        while isRunning {
            if MonotonicClock.now() - lastLineTime >= clientIdleTimeout { return }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, pollMs)
            if r < 0 { if errno == EINTR { continue }; return }
            if r == 0 { continue }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return }
            var n: Int
            repeat {
                n = read(fd, &chunk, chunk.count)
            } while n < 0 && errno == EINTR
            if n <= 0 { return }
            buffer.append(chunk, count: n)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                lastLineTime = MonotonicClock.now()
                guard respond(to: line, on: fd) else { return }
            }
            if buffer.count > HelperProtocol.maxLineBytes {
                _ = send(HelperResponse.failure(HelperProtocolError.tooLong.description, forced: controller.isForced), on: fd)
                return
            }
        }
    }

    private func respond(to line: Data, on fd: Int32) -> Bool {
        switch HelperProtocol.parse(line: line) {
        case .success(let req):
            return send(controller.handle(req), on: fd)
        case .failure(.empty):
            return true
        case .failure(.tooLong):
            _ = send(.failure(HelperProtocolError.tooLong.description, forced: controller.isForced), on: fd)
            return false
        case .failure(let e):
            return send(.failure(e.description, forced: controller.isForced), on: fd)
        }
    }

    private func send(_ response: HelperResponse, on fd: Int32) -> Bool {
        let data = HelperProtocol.encode(response)
        return data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                off += n
            }
            return true
        }
    }
}

// MARK: - Client

public enum HelperClientError: Error, Equatable, CustomStringConvertible, Sendable {
    case notInstalled
    case unreachable(String)
    case badResponse
    public var description: String {
        switch self {
        case .notInstalled: return "Helper not installed"
        case .unreachable(let m): return "Helper unreachable: \(m)"
        case .badResponse: return "Bad response from helper"
        }
    }
}

public enum HelperStatus: Equatable, Sendable {
    case unknown
    case notInstalled
    case unreachable(String)
    case connected
}

/// App-side client: lazy connect, reconnect on failure, optional heartbeat.
/// All mutable socket/timer state is serialized onto `queue`.
public final class ThermaHelperClient: @unchecked Sendable {
    public let path: String
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "io.github.gitpash.therma.helper-client")
    private let statusLock = NSLock()
    private var fd: Int32 = -1
    private var _status: HelperStatus = .unknown
    private var lastSend: TimeInterval = -Double.greatestFiniteMagnitude
    private var timer: DispatchSourceTimer?

    public init(path: String = HelperProtocol.defaultSocketPath, timeout: TimeInterval = 1.5) {
        self.path = path
        self.timeout = timeout
    }

    deinit { timer?.cancel(); if fd >= 0 { close(fd) } }

    public var status: HelperStatus { statusLock.lock(); defer { statusLock.unlock() }; return _status }
    private func setStatus(_ s: HelperStatus) { statusLock.lock(); _status = s; statusLock.unlock() }

    /// Asynchronous send; the blocking socket work happens on a private serial queue.
    public func send(_ request: HelperRequest) async -> Result<HelperResponse, HelperClientError> {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: self.sendLocked(request)) }
        }
    }

    /// Blocking send. Call from a non-main queue (or tests).
    public func sendBlocking(_ request: HelperRequest) -> Result<HelperResponse, HelperClientError> {
        queue.sync { sendLocked(request) }
    }

    private func sendLocked(_ request: HelperRequest) -> Result<HelperResponse, HelperClientError> {
        lastSend = MonotonicClock.now()
        for attempt in 0..<2 {
            if fd < 0 {
                switch connectSocket() {
                case .success(let s): fd = s
                case .failure(let e):
                    setStatus(e == .notInstalled ? .notInstalled : .unreachable("\(e)"))
                    return .failure(e)
                }
            }
            if let resp = roundTrip(request) {
                setStatus(.connected)
                return .success(resp)
            }
            close(fd); fd = -1  // stale connection (daemon restarted?) → retry once with a fresh one
            if attempt == 1 { break }
        }
        setStatus(.unreachable("no response"))
        return .failure(.unreachable("no response"))
    }

    public func disconnect() {
        queue.sync {
            timer?.cancel()
            timer = nil
            if fd >= 0 { close(fd); fd = -1 }
            setStatus(.unknown)
        }
    }

    /// Sends a ping every `interval` seconds when nothing else was sent recently.
    public func startHeartbeat(interval: TimeInterval = 2) {
        queue.sync {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + interval, repeating: interval)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                if MonotonicClock.now() - self.lastSend >= interval * 0.9 {
                    _ = self.sendLocked(.ping)
                }
            }
            timer = t
            t.resume()
        }
    }

    public func stopHeartbeat() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func connectSocket() -> Result<Int32, HelperClientError> {
        guard FileManager.default.fileExists(atPath: path) else { return .failure(.notInstalled) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return .failure(.unreachable("path too long")) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return .failure(.unreachable("socket: \(String(cString: strerror(errno)))")) }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard r == 0 else {
            let msg = String(cString: strerror(errno))
            close(s)
            return .failure(.unreachable(msg))
        }
        return .success(s)
    }

    private func roundTrip(_ request: HelperRequest) -> HelperResponse? {
        let data = HelperProtocol.encode(request)
        let ok = data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                off += n
            }
            return true
        }
        guard ok else { return nil }
        var buf = Data()
        var byte = [UInt8](repeating: 0, count: 512)
        while buf.count < 65_536 {
            let n = read(fd, &byte, byte.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buf.append(byte, count: n)
            if let nl = buf.firstIndex(of: 0x0A) {
                return try? JSONDecoder().decode(HelperResponse.self, from: buf.subdata(in: buf.startIndex..<nl))
            }
        }
        return nil
    }
}
