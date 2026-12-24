import Darwin
import Foundation

public enum IPCTransportError: Error, LocalizedError, Sendable, Equatable {
    case pathTooLong(String, limit: Int)
    case socketUnavailable(String, errno: Int32)
    case serverAlreadyRunning(String)
    case systemError(String, errno: Int32)
    case payloadTooLarge(Int, max: Int)
    case unauthorizedPeer
    case invalidResponse(String)
    case closed

    public var errorDescription: String? {
        switch self {
        case let .pathTooLong(path, limit):
            return "Socket path exceeds \(limit) bytes: \(path)"
        case let .socketUnavailable(path, code):
            return "BarX IPC socket unavailable at \(path) (\(String(cString: strerror(code))))"
        case let .serverAlreadyRunning(path):
            return "Another BarX IPC server is already listening at \(path)"
        case let .systemError(context, code):
            return "\(context): \(String(cString: strerror(code)))"
        case let .payloadTooLarge(size, max):
            return "IPC payload size \(size) bytes exceeds limit of \(max) bytes"
        case .unauthorizedPeer:
            return "Rejected IPC peer with mismatched effective user ID"
        case let .invalidResponse(detail):
            return "Invalid IPC response: \(detail)"
        case .closed:
            return "IPC connection closed"
        }
    }
}

public enum IPCTransport {
    public static let maxRequestBytes = 64 * 1024
    public static let maxResponseBytes = 4 * 1024 * 1024
    public static let ioTimeoutSeconds: Int = 5

    public static var defaultSocketPath: String {
        if let override = ProcessInfo.processInfo.environment[IPCProtocol.socketEnvVar],
           !override.isEmpty {
            return override
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("BarX", isDirectory: true)
            .appendingPathComponent("barx.sock", isDirectory: false)
            .path
    }

    static var sunPathLimit: Int {
        // Reserve 1 byte for NUL terminator.
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    static func makeSockAddr(path: String) throws -> (sockaddr_un, socklen_t) {
        let utf8 = Array(path.utf8)
        guard !utf8.isEmpty else {
            throw IPCTransportError.systemError("Socket path must not be empty", errno: EINVAL)
        }
        guard !utf8.contains(0) else {
            throw IPCTransportError.systemError("Socket path must not contain NUL bytes", errno: EINVAL)
        }
        guard utf8.count <= sunPathLimit else {
            throw IPCTransportError.pathTooLong(path, limit: sunPathLimit)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() {
                buffer[i] = byte
            }
        }
        let length = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count + 1)
        addr.sun_len = UInt8(length)
        return (addr, length)
    }

    static func setCloseOnExec(fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    static func setNonBlocking(fd: Int32, enabled: Bool) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            let nextFlags = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)
            _ = fcntl(fd, F_SETFL, nextFlags)
        }
    }

    static func setNoSigPipe(fd: Int32) -> Bool {
        var existing: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &existing, &len) == 0, existing != 0 {
            return true
        }
        var noSigPipe: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static func configureSocketTimeouts(fd: Int32, seconds: Int) {
        let clampedSeconds = max(1, seconds)
        var tv = timeval(tv_sec: clampedSeconds, tv_usec: 0)
        withUnsafePointer(to: &tv) { ptr in
            let size = socklen_t(MemoryLayout<timeval>.size)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, size)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, size)
        }
        _ = setNoSigPipe(fd: fd)
    }

    static func writeAll(fd: Int32, data: Data) throws {
        // Never issue send() without SO_NOSIGPIPE; on Darwin, setsockopt(SO_NOSIGPIPE) fails with
        // EINVAL on an accepted socket whose peer already disconnected, and calling send() then
        // would terminate the process with SIGPIPE.
        guard setNoSigPipe(fd: fd) else {
            throw IPCTransportError.systemError("Socket write failed", errno: EPIPE)
        }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuffer.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), rawBuffer.count - totalSent, 0)
                if sent < 0 {
                    if errno == EINTR { continue }
                    throw IPCTransportError.systemError("Socket write failed", errno: errno)
                }
                if sent == 0 {
                    throw IPCTransportError.closed
                }
                totalSent += sent
            }
        }
    }

    /// Reads bytes until newline (`\n`) or EOF. Throws `payloadTooLarge` if more than `maxBytes` are received.
    static func readLine(fd: Int32, maxBytes: Int) throws -> Data {
        guard maxBytes >= 0 else {
            throw IPCTransportError.payloadTooLarge(0, max: maxBytes)
        }
        var result = Data()
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { chunk in
            guard let base = chunk.baseAddress else {
                return result
            }
            while true {
                let received = Darwin.recv(fd, base, chunk.count, 0)
                if received < 0 {
                    if errno == EINTR { continue }
                    throw IPCTransportError.systemError("Socket read failed", errno: errno)
                }
                if received == 0 {
                    break
                }
                let slice = UnsafeBufferPointer(start: base, count: received)
                if let newlineIndex = slice.firstIndex(of: 0x0A) {
                    if result.count + newlineIndex > maxBytes {
                        throw IPCTransportError.payloadTooLarge(result.count + newlineIndex, max: maxBytes)
                    }
                    result.append(base, count: newlineIndex)
                    break
                } else {
                    if result.count + received > maxBytes {
                        throw IPCTransportError.payloadTooLarge(result.count + received, max: maxBytes)
                    }
                    result.append(base, count: received)
                }
            }
            return result
        }
    }

    static func connectSocket(path: String, timeoutSeconds: Int) throws -> Int32 {
        var (addr, addrLen) = try makeSockAddr(path: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCTransportError.systemError("Could not create Unix socket", errno: errno)
        }
        setCloseOnExec(fd: fd)
        configureSocketTimeouts(fd: fd, seconds: timeoutSeconds)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        if result != 0 {
            let code = errno
            close(fd)
            if code == ENOENT || code == ECONNREFUSED {
                throw IPCTransportError.socketUnavailable(path, errno: code)
            }
            throw IPCTransportError.systemError("Could not connect to socket \(path)", errno: code)
        }
        return fd
    }
}

public final class LocalIPCServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (IPCRequest) async -> IPCResponse

    @TaskLocal private static var activeRequestContext: (serverID: ObjectIdentifier, fd: Int32)?

    static let maxConcurrentClients = 16

    public let socketPath: String
    private let handler: RequestHandler
    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "BarX.IPC.Accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "BarX.IPC.Clients", qos: .userInitiated, attributes: .concurrent)
    private var listeningFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var ownsSocketFile = false
    private var isStarting = false
    private var isStopping = false
    private var generation: UInt64 = 0
    private var activeClientFDs: Set<Int32> = []
    private var gracefulReplyFDs: Set<Int32> = []

    var activeClientCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeClientFDs.count
    }

    public init(socketPath: String = IPCTransport.defaultSocketPath, handler: @escaping RequestHandler) {
        self.socketPath = socketPath
        self.handler = handler
    }

    public func start() throws {
        lock.lock()
        guard listeningFD < 0, !isStarting else {
            lock.unlock()
            return
        }
        isStarting = true
        isStopping = false
        generation &+= 1
        let startGen = generation
        lock.unlock()

        var committed = false
        defer {
            if !committed {
                lock.lock()
                isStarting = false
                lock.unlock()
            }
        }

        var (addr, addrLen) = try IPCTransport.makeSockAddr(path: socketPath)

        // Ensure parent directory exists; only chmod directories BarX created or its own default App Support dir.
        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        let parentExisted = FileManager.default.fileExists(atPath: parentURL.path)
        let defaultParentPath = URL(fileURLWithPath: IPCTransport.defaultSocketPath).deletingLastPathComponent().path
        try FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        if !parentExisted || parentURL.path == defaultParentPath {
            _ = chmod(parentURL.path, 0o700)
        }

        // Check existing path: refuse to hijack a live server, only unlink stale sockets.
        var statBuf = stat()
        if lstat(socketPath, &statBuf) == 0 {
            if (statBuf.st_mode & S_IFMT) != S_IFSOCK {
                throw IPCTransportError.systemError("Existing path is not a socket: \(socketPath)", errno: EEXIST)
            }
            do {
                let probeFD = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 1)
                close(probeFD)
                throw IPCTransportError.serverAlreadyRunning(socketPath)
            } catch IPCTransportError.socketUnavailable(_, let code) where code == ECONNREFUSED || code == ENOENT {
                if unlink(socketPath) != 0 && errno != ENOENT {
                    throw IPCTransportError.systemError("Could not remove stale socket \(socketPath)", errno: errno)
                }
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCTransportError.systemError("Could not create listening socket", errno: errno)
        }
        IPCTransport.setCloseOnExec(fd: fd)
        // Inherit SO_NOSIGPIPE onto every accepted socket at kernel creation time, even if a
        // client disconnects before accept() runs.
        _ = IPCTransport.setNoSigPipe(fd: fd)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        if bindResult != 0 {
            let code = errno
            close(fd)
            throw IPCTransportError.systemError("Could not bind socket \(socketPath)", errno: code)
        }

        if chmod(socketPath, 0o600) != 0 {
            let code = errno
            close(fd)
            _ = unlink(socketPath)
            throw IPCTransportError.systemError("Could not chmod socket \(socketPath)", errno: code)
        }

        if listen(fd, 16) != 0 {
            let code = errno
            close(fd)
            _ = unlink(socketPath)
            throw IPCTransportError.systemError("Could not listen on socket \(socketPath)", errno: code)
        }

        IPCTransport.setNonBlocking(fd: fd, enabled: true)

        lock.lock()
        if isStopping || generation != startGen {
            isStarting = false
            committed = true
            lock.unlock()
            close(fd)
            _ = unlink(socketPath)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.drainAcceptLoop(listeningFD: fd, startGeneration: startGen)
        }
        source.setCancelHandler {
            close(fd)
        }

        listeningFD = fd
        acceptSource = source
        ownsSocketFile = true
        isStarting = false
        committed = true
        // Resume inside the lock so stop() can never cancel a suspended DispatchSource.
        source.resume()
        lock.unlock()
    }

    public func stop() {
        let callerFD: Int32? = {
            guard let ctx = Self.activeRequestContext, ctx.serverID == ObjectIdentifier(self) else {
                return nil
            }
            return ctx.fd
        }()

        lock.lock()
        isStopping = true
        generation &+= 1
        let source = acceptSource
        acceptSource = nil
        let shouldUnlink = ownsSocketFile
        listeningFD = -1
        ownsSocketFile = false
        // Shut down active client sockets under lock so finishClientFD cannot close and let
        // another thread reuse the same FD number before shutdown() executes.
        for cfd in activeClientFDs {
            if cfd == callerFD {
                gracefulReplyFDs.insert(cfd)
            } else {
                _ = shutdown(cfd, SHUT_RDWR)
            }
        }
        lock.unlock()

        source?.cancel()
        if shouldUnlink {
            _ = unlink(socketPath)
        }
    }

    deinit {
        stop()
    }

    private func isGenerationActive(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isStopping && generation == gen
    }

    private func consumeGracefulReply(_ fd: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gracefulReplyFDs.remove(fd) != nil
    }

    private func finishClientFD(_ fd: Int32) {
        lock.lock()
        let removed = activeClientFDs.remove(fd) != nil
        gracefulReplyFDs.remove(fd)
        lock.unlock()
        if removed {
            close(fd)
        }
    }

    private func drainAcceptLoop(listeningFD: Int32, startGeneration: UInt64) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listeningFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                let code = errno
                if code == EINTR {
                    continue
                }
                if (code == EMFILE || code == ENFILE || code == ENOBUFS || code == ENOMEM) && isGenerationActive(startGeneration) {
                    usleep(50_000)
                }
                return
            }

            IPCTransport.setCloseOnExec(fd: clientFD)
            // BSD/macOS accept() inherits O_NONBLOCK from the listening socket; restore blocking I/O
            // for SO_RCVTIMEO/SO_SNDTIMEO client reads and writes.
            IPCTransport.setNonBlocking(fd: clientFD, enabled: false)

            lock.lock()
            let stopping = isStopping || generation != startGeneration
            let atCapacity = activeClientFDs.count >= Self.maxConcurrentClients
            if !stopping && !atCapacity {
                activeClientFDs.insert(clientFD)
            }
            lock.unlock()

            if stopping || atCapacity {
                close(clientFD)
                continue
            }

            let handler = self.handler
            clientQueue.async { [weak self] in
                guard let self else {
                    close(clientFD)
                    return
                }
                self.handleClientBlocking(fd: clientFD, generation: startGeneration, handler: handler)
            }
        }
    }

    private func handleClientBlocking(fd: Int32, generation: UInt64, handler: @escaping RequestHandler) {
        var euid: uid_t = 0
        var egid: gid_t = 0
        if getpeereid(fd, &euid, &egid) != 0 || euid != geteuid() {
            finishClientFD(fd)
            return
        }

        IPCTransport.configureSocketTimeouts(fd: fd, seconds: IPCTransport.ioTimeoutSeconds)

        let request: IPCRequest
        do {
            let line = try IPCTransport.readLine(fd: fd, maxBytes: IPCTransport.maxRequestBytes)
            guard !line.isEmpty else {
                finishClientFD(fd)
                return
            }
            do {
                request = try JSONDecoder().decode(IPCRequest.self, from: line)
            } catch {
                try? Self.writeResponse(.failure(code: "invalid_request", message: error.localizedDescription), to: fd)
                finishClientFD(fd)
                return
            }
        } catch let err as IPCTransportError {
            switch err {
            case .payloadTooLarge:
                try? Self.writeResponse(.failure(code: "payload_too_large", message: err.localizedDescription), to: fd)
            default:
                break
            }
            finishClientFD(fd)
            return
        } catch {
            finishClientFD(fd)
            return
        }

        guard isGenerationActive(generation) else {
            try? Self.writeResponse(.failure(id: request.id, code: "ipc_disabled", message: "BarX IPC server is stopped."), to: fd)
            finishClientFD(fd)
            return
        }

        Task { [weak self] in
            guard let self else {
                close(fd)
                return
            }
            defer { self.finishClientFD(fd) }
            guard self.isGenerationActive(generation) else {
                try? Self.writeResponse(.failure(id: request.id, code: "ipc_disabled", message: "BarX IPC server is stopped."), to: fd)
                return
            }
            let serverID = ObjectIdentifier(self)
            let response = await Self.$activeRequestContext.withValue((serverID: serverID, fd: fd)) {
                await handler(request)
            }
            guard self.isGenerationActive(generation) || self.consumeGracefulReply(fd) else {
                return
            }
            try? Self.writeResponse(response, to: fd)
        }
    }

    private static func writeResponse(_ response: IPCResponse, to fd: Int32) throws {
        var encoded = try JSONEncoder().encode(response)
        if encoded.count > IPCTransport.maxResponseBytes {
            encoded = try JSONEncoder().encode(
                IPCResponse.failure(
                    id: response.id,
                    code: "response_too_large",
                    message: "Response size \(encoded.count) bytes exceeds limit of \(IPCTransport.maxResponseBytes) bytes"
                )
            )
        }
        encoded.append(0x0A)
        try IPCTransport.writeAll(fd: fd, data: encoded)
    }
}

public struct LocalIPCClient: Sendable {
    public let socketPath: String
    public let timeoutSeconds: Int

    public init(
        socketPath: String = IPCTransport.defaultSocketPath,
        timeoutSeconds: Int = IPCTransport.ioTimeoutSeconds
    ) {
        self.socketPath = socketPath
        self.timeoutSeconds = timeoutSeconds
    }

    public func send(_ request: IPCRequest) throws -> IPCResponse {
        var payload = try JSONEncoder().encode(request)
        if payload.count > IPCTransport.maxRequestBytes {
            throw IPCTransportError.payloadTooLarge(payload.count, max: IPCTransport.maxRequestBytes)
        }
        payload.append(0x0A)

        let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: timeoutSeconds)
        defer { close(fd) }

        try IPCTransport.writeAll(fd: fd, data: payload)
        let line = try IPCTransport.readLine(fd: fd, maxBytes: IPCTransport.maxResponseBytes)
        guard !line.isEmpty else {
            throw IPCTransportError.invalidResponse("Empty response from server")
        }
        let response: IPCResponse
        do {
            response = try JSONDecoder().decode(IPCResponse.self, from: line)
        } catch {
            throw IPCTransportError.invalidResponse(error.localizedDescription)
        }
        guard response.schemaVersion == IPCProtocol.ipcSchemaVersion else {
            throw IPCTransportError.invalidResponse("Unsupported schemaVersion \(response.schemaVersion)")
        }
        if let reqID = request.id, let respID = response.id, reqID != respID {
            throw IPCTransportError.invalidResponse("Mismatched response id")
        }
        if response.ok && response.result == nil {
            throw IPCTransportError.invalidResponse("Missing result for ok response")
        }
        if !response.ok && response.error == nil {
            throw IPCTransportError.invalidResponse("Missing error for failed response")
        }
        return response
    }
}
