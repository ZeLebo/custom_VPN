import Darwin
import Foundation

public enum CoreSessionError: Error, LocalizedError, Sendable {
    case invalidExecutable(String)
    case invalidHomeDirectory(String)
    case invalidRequest(String)
    case requestInFlight
    case socketSetupFailed(String)
    case processLaunchFailed(String)
    case connectTimedOut(TimeInterval)
    case processExitedBeforeConnect(Int32)
    case requestTimedOut(method: String, timeout: TimeInterval)
    case rpcFailed(method: String, code: Int, response: Data)
    case invalidResponse(String)
    case frameTooLarge(maxBytes: Int)
    case disconnected(String?)
    case closed

    public var errorDescription: String? {
        switch self {
        case .invalidExecutable(let msg): return "Invalid core executable: \(msg)"
        case .invalidHomeDirectory(let msg): return "Invalid home directory: \(msg)"
        case .invalidRequest(let msg): return "Invalid RPC request: \(msg)"
        case .requestInFlight: return "Another RPC request is already in flight"
        case .socketSetupFailed(let msg): return "Unix socket setup failed: \(msg)"
        case .processLaunchFailed(let msg): return "Failed to launch core process: \(msg)"
        case .connectTimedOut(let timeout): return "Core did not connect within \(timeout)s"
        case .processExitedBeforeConnect(let code): return "Core exited with status \(code) before connecting"
        case .requestTimedOut(let method, let timeout): return "RPC '\(method)' timed out after \(timeout)s"
        case .rpcFailed(let method, let code, _): return "RPC '\(method)' failed with code \(code)"
        case .invalidResponse(let msg): return "Invalid response from core: \(msg)"
        case .frameTooLarge(let max): return "Incoming frame exceeded \(max) bytes"
        case .disconnected(let msg): return msg.map { "Core disconnected: \($0)" } ?? "Core disconnected"
        case .closed: return "CoreSession is closed"
        }
    }
}

public actor CoreSession {
    internal static let defaultConnectTimeout: TimeInterval = 5.0
    internal static let defaultRequestTimeout: TimeInterval = 5.0
    internal static let defaultMaxFrameBytes: Int = 4 * 1024 * 1024

    private struct OutgoingRequest: Encodable {
        let id: String
        let method: String
        let data: String?

        private enum CodingKeys: String, CodingKey { case id, method, data }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(method, forKey: .method)
            if let data {
                try container.encode(data, forKey: .data)
            } else {
                try container.encodeNil(forKey: .data)
            }
        }
    }

    private let resources: SessionResources
    private let defaultRequestTimeout: TimeInterval
    private let jsonEncoder: JSONEncoder
    private var isRequestInFlight = false
    private var waiters: [QueueWaiter] = []
    private var isClosed = false
    private var cleanupTask: Task<Void, Never>?

    private init(resources: SessionResources, defaultRequestTimeout: TimeInterval) {
        self.resources = resources
        self.defaultRequestTimeout = defaultRequestTimeout
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        self.jsonEncoder = encoder
    }

    deinit {
        resources.cleanupSyncForDeinit()
    }

    public static func launch(executable: URL, homeDirectory: URL) async throws -> CoreSession {
        try await launch(
            executable: executable,
            homeDirectory: homeDirectory,
            connectTimeout: defaultConnectTimeout,
            requestTimeout: defaultRequestTimeout,
            maxFrameBytes: defaultMaxFrameBytes
        )
    }

    static func launchVerifiedInstalledCore(matching bundled: URL, homeDirectory: URL) async throws -> CoreSession {
        let installed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.github.zelebo.customvpn/cores/FlClashCore")
        let candidate = try await Task.detached {
            try validateExecutable(installed, existingRootCore: true)
            let installedBytes = try Data(contentsOf: installed, options: .mappedIfSafe)
            let bundledBytes = try Data(contentsOf: bundled, options: .mappedIfSafe)
            guard !bundledBytes.isEmpty, installedBytes == bundledBytes else {
                throw CoreSessionError.invalidExecutable("Installed privileged core differs from the bundled binary")
            }
            return installed
        }.value
        return try await launch(executable: candidate, homeDirectory: homeDirectory, connectTimeout: defaultConnectTimeout, existingRootCore: true)
    }

    internal static func launch(
        executable: URL,
        homeDirectory: URL,
        connectTimeout: TimeInterval,
        requestTimeout: TimeInterval = defaultRequestTimeout,
        maxFrameBytes: Int = defaultMaxFrameBytes,
        existingRootCore: Bool = false
    ) async throws -> CoreSession {
        try validateExecutable(executable, existingRootCore: existingRootCore)
        try validateHomeDirectory(homeDirectory)
        guard maxFrameBytes > 0 else {
            throw CoreSessionError.socketSetupFailed("maxFrameBytes must be positive")
        }

        let connectLimit = clampTimeout(connectTimeout)
        let requestLimit = clampTimeout(requestTimeout)
        let (socketDirURL, socketPath) = try makePrivateSocketDirectory()

        let listenFD: Int32
        do {
            listenFD = try createListeningUnixSocket(at: socketPath)
        } catch {
            try? FileManager.default.removeItem(at: socketDirURL)
            throw error
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = [socketPath]
        var env = ProcessInfo.processInfo.environment
        env["SAFE_PATHS"] = homeDirectory.path
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            Darwin.close(listenFD)
            try? FileManager.default.removeItem(at: socketDirURL)
            throw CoreSessionError.processLaunchFailed(error.localizedDescription)
        }

        let clientFD: Int32
        do {
            clientFD = try await acceptClient(listenFD: listenFD, process: process, timeout: connectLimit)
        } catch {
            await SessionResources.terminateAndReap(process, gracePeriod: 0.5)
            try? FileManager.default.removeItem(at: socketDirURL)
            throw error
        }

        let transport = SerialSocketWorker(fd: clientFD, maxFrameBytes: maxFrameBytes)
        let resources = SessionResources(process: process, socketDirURL: socketDirURL, transport: transport)
        return CoreSession(resources: resources, defaultRequestTimeout: requestLimit)
    }

    public func request(_ method: String, payload: String? = nil) async throws -> Data {
        try await request(method, payload: payload, timeout: defaultRequestTimeout)
    }

    public func requestBatch(
        _ method: String,
        payloads: [String],
        timeout: TimeInterval? = nil,
        onResult: (@Sendable (Int, Result<Data, CoreSessionError>) -> Void)? = nil
    ) async throws -> [Result<Data, CoreSessionError>] {
        guard !isClosed else { throw CoreSessionError.closed }
        guard !method.isEmpty else { throw CoreSessionError.invalidRequest("Method must not be empty") }
        guard !payloads.isEmpty else { return [] }
        try Task.checkCancellation()

        let boundedTimeout = Self.clampTimeout(timeout ?? defaultRequestTimeout)
        var items: [(id: String, frame: Data)] = []
        items.reserveCapacity(payloads.count)
        for payload in payloads {
            let requestID = UUID().uuidString
            do {
                var frame = try jsonEncoder.encode(OutgoingRequest(id: requestID, method: method, data: payload))
                frame.append(0x0A)
                items.append((id: requestID, frame: frame))
            } catch {
                throw CoreSessionError.invalidRequest("Failed to encode request: \(error.localizedDescription)")
            }
        }

        try await acquireTurn()
        defer { releaseTurn() }
        guard !isClosed else { throw CoreSessionError.closed }
        try Task.checkCancellation()

        do {
            return try await resources.transport.performBatchRPC(
                items: items,
                expectedMethod: method,
                timeout: boundedTimeout,
                onResult: onResult
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let rpcError as CoreSessionError {
            switch rpcError {
            case .rpcFailed, .invalidRequest, .closed:
                throw rpcError
            default:
                await close()
                throw rpcError
            }
        } catch {
            await close()
            throw error
        }
    }

    internal func request(_ method: String, payload: String? = nil, timeout: TimeInterval) async throws -> Data {
        guard !isClosed else { throw CoreSessionError.closed }
        guard !method.isEmpty else { throw CoreSessionError.invalidRequest("Method must not be empty") }
        try Task.checkCancellation()

        let requestID = UUID().uuidString
        let boundedTimeout = Self.clampTimeout(timeout)
        var frame: Data
        do {
            frame = try jsonEncoder.encode(OutgoingRequest(id: requestID, method: method, data: payload))
            frame.append(0x0A)
        } catch {
            throw CoreSessionError.invalidRequest("Failed to encode request: \(error.localizedDescription)")
        }

        try await acquireTurn()
        defer { releaseTurn() }
        guard !isClosed else { throw CoreSessionError.closed }
        try Task.checkCancellation()

        do {
            return try await resources.transport.performRPC(
                frame: frame,
                expectedID: requestID,
                expectedMethod: method,
                timeout: boundedTimeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let rpcError as CoreSessionError {
            switch rpcError {
            case .rpcFailed, .invalidRequest, .closed:
                throw rpcError
            default:
                await close()
                throw rpcError
            }
        } catch {
            await close()
            throw error
        }
    }

    public func close() async {
        isClosed = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(with: .failure(CoreSessionError.closed))
        }
        if cleanupTask == nil {
            cleanupTask = Task.detached { [resources] in await resources.closeAsync() }
        }
        await cleanupTask?.value
    }

    private func acquireTurn() async throws {
        guard !isClosed else { throw CoreSessionError.closed }
        try Task.checkCancellation()
        if !isRequestInFlight {
            isRequestInFlight = true
            return
        }
        let waiter = QueueWaiter()
        waiters.append(waiter)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                waiter.install(cont)
            }
        } onCancel: {
            if waiter.resume(with: .failure(CancellationError())) {
                Task { await self.pruneWaiter(id: waiter.id) }
            }
        }
    }

    private func releaseTurn() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            if isClosed {
                next.resume(with: .failure(CoreSessionError.closed))
                continue
            }
            if next.resume(with: .success(())) {
                return
            }
        }
        isRequestInFlight = false
    }

    private func pruneWaiter(id: UUID) {
        waiters.removeAll { $0.id == id }
    }

    private static func clampTimeout(_ value: TimeInterval) -> TimeInterval {
        value.isFinite ? min(max(value, 0.01), 60.0) : defaultRequestTimeout
    }

    private static func validateExecutable(_ url: URL, existingRootCore: Bool = false) throws {
        guard url.isFileURL, !url.path.isEmpty else {
            throw CoreSessionError.invalidExecutable("Executable URL must be a non-empty file URL")
        }
        var lst = stat()
        guard Darwin.lstat(url.path, &lst) == 0 else {
            throw CoreSessionError.invalidExecutable("Cannot inspect executable: \(posixError(errno))")
        }
        guard (lst.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw CoreSessionError.invalidExecutable("Executable must be a regular file")
        }
        if existingRootCore {
            guard lst.st_uid == 0, (lst.st_mode & mode_t(S_ISUID)) != 0,
                  (lst.st_mode & (mode_t(S_IWGRP) | mode_t(S_IWOTH))) == 0 else {
                throw CoreSessionError.invalidExecutable("Installed privileged core ownership or permissions are invalid")
            }
        } else if (lst.st_mode & (mode_t(S_ISUID) | mode_t(S_ISGID))) != 0 {
            throw CoreSessionError.invalidExecutable("Executable must not have setuid or setgid bits")
        }
        guard Darwin.access(url.path, X_OK) == 0 else {
            throw CoreSessionError.invalidExecutable("Executable is not executable by current user")
        }
    }

    private static func validateHomeDirectory(_ url: URL) throws {
        guard url.isFileURL, !url.path.isEmpty else {
            throw CoreSessionError.invalidHomeDirectory("Home directory URL must be a non-empty file URL")
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
            throw CoreSessionError.invalidHomeDirectory("Home directory path exists and is not a directory")
        }
    }

    private static func makePrivateSocketDirectory() throws -> (URL, String) {
        let maxPath = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let dirTemplate = "cs-XXXXXX"
        let socketName = "c.sock"
        for rawBase in [FileManager.default.temporaryDirectory.path, "/tmp"] {
            let base = rawBase.hasSuffix("/") ? String(rawBase.dropLast()) : rawBase
            guard !base.isEmpty,
                  base.utf8.count + 1 + dirTemplate.utf8.count + 1 + socketName.utf8.count < maxPath else {
                continue
            }
            var bytes = Array("\(base)/\(dirTemplate)".utf8CString)
            let created: String? = bytes.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress, let res = Darwin.mkdtemp(ptr) else { return nil }
                return String(cString: res)
            }
            if let dirPath = created {
                _ = Darwin.chmod(dirPath, mode_t(0o700))
                return (URL(fileURLWithPath: dirPath, isDirectory: true), "\(dirPath)/\(socketName)")
            }
        }
        throw CoreSessionError.socketSetupFailed("Could not create private socket directory: \(posixError(errno))")
    }

    private static func createListeningUnixSocket(at socketPath: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CoreSessionError.socketSetupFailed("socket() failed: \(posixError(errno))")
        }
        do {
            try configureSocket(fd)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8)
            guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
                throw CoreSessionError.socketSetupFailed("Socket path exceeds sun_path limit")
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                _ = buf.initializeMemory(as: UInt8.self, repeating: 0)
                for (index, byte) in pathBytes.enumerated() { buf[index] = byte }
            }
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            addr.sun_len = UInt8(addrLen)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, addrLen) }
            }
            guard bound == 0 else {
                throw CoreSessionError.socketSetupFailed("bind() failed: \(posixError(errno))")
            }
            _ = Darwin.chmod(socketPath, mode_t(0o600))
            guard Darwin.listen(fd, 1) == 0 else {
                throw CoreSessionError.socketSetupFailed("listen() failed: \(posixError(errno))")
            }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func acceptClient(listenFD: Int32, process: Process, timeout: TimeInterval) async throws -> Int32 {
        let cancelFlag = AtomicFlag()
        let box = ProcessBox(process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { Darwin.close(listenFD) }
                    let deadline = ProcessInfo.processInfo.systemUptime + timeout
                    while true {
                        if cancelFlag.value {
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        let clientFD = Darwin.accept(listenFD, nil, nil)
                        if clientFD >= 0 {
                            do {
                                try configureSocket(clientFD)
                                cont.resume(returning: clientFD)
                            } catch {
                                Darwin.close(clientFD)
                                cont.resume(throwing: error)
                            }
                            return
                        }
                        let err = errno
                        if err == EINTR { continue }
                        if err != EAGAIN && err != EWOULDBLOCK {
                            cont.resume(throwing: CoreSessionError.socketSetupFailed("accept() failed: \(posixError(err))"))
                            return
                        }
                        if !box.process.isRunning {
                            cont.resume(throwing: CoreSessionError.processExitedBeforeConnect(box.process.terminationStatus))
                            return
                        }
                        let remainingMs = Int32(((deadline - ProcessInfo.processInfo.systemUptime) * 1000.0).rounded(.up))
                        if remainingMs <= 0 {
                            cont.resume(throwing: CoreSessionError.connectTimedOut(timeout))
                            return
                        }
                        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
                        _ = Darwin.poll(&pfd, 1, min(remainingMs, 25))
                    }
                }
            }
        } onCancel: {
            cancelFlag.set()
        }
    }
}

private func configureSocket(_ fd: Int32) throws {
    if Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 {
        throw CoreSessionError.socketSetupFailed("fcntl(FD_CLOEXEC) failed: \(posixError(errno))")
    }
    let flags = Darwin.fcntl(fd, F_GETFL, 0)
    if flags < 0 || Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 {
        throw CoreSessionError.socketSetupFailed("fcntl(O_NONBLOCK) failed: \(posixError(errno))")
    }
    var one: Int32 = 1
    if Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) < 0 {
        throw CoreSessionError.socketSetupFailed("setsockopt(SO_NOSIGPIPE) failed: \(posixError(errno))")
    }
}

private func posixError(_ code: Int32) -> String {
    Darwin.strerror(code).map { "\(String(cString: $0)) (errno \(code))" } ?? "errno \(code)"
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}

private final class QueueWaiter: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var settled = false
    private var earlyResult: Result<Void, any Error>?

    func install(_ continuation: CheckedContinuation<Void, any Error>) {
        lock.lock()
        if let earlyResult {
            settled = true
            lock.unlock()
            continuation.resume(with: earlyResult)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    @discardableResult
    func resume(with result: Result<Void, any Error>) -> Bool {
        lock.lock()
        guard !settled else {
            lock.unlock()
            return false
        }
        settled = true
        if let continuation = self.continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
            return true
        }
        earlyResult = result
        lock.unlock()
        return true
    }
}

private final class ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

private final class SessionResources: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private let socketDirURL: URL
    let transport: SerialSocketWorker
    private var dirRemoved = false

    init(process: Process, socketDirURL: URL, transport: SerialSocketWorker) {
        self.process = process
        self.socketDirURL = socketDirURL
        self.transport = transport
    }

    func closeAsync() async {
        await transport.closeAsync()
        await Self.terminateAndReap(process, gracePeriod: 0.5)
        removeSocketDirOnce()
    }

    func cleanupSyncForDeinit() {
        transport.closeSyncForDeinit()
        if process.isRunning { process.terminate() }
        removeSocketDirOnce()
    }

    private func removeSocketDirOnce() {
        lock.lock()
        let shouldRemove = !dirRemoved
        dirRemoved = true
        lock.unlock()
        if shouldRemove { try? FileManager.default.removeItem(at: socketDirURL) }
    }

    static func terminateAndReap(_ process: Process, gracePeriod: TimeInterval) async {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        await waitForExit(process, timeout: max(0, gracePeriod))
        if process.isRunning && pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
            await waitForExit(process, timeout: 1.0)
        }
    }

    private static func waitForExit(_ process: Process, timeout: TimeInterval) async {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while process.isRunning {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let delayNs = Int((min(remaining, 0.01) * 1_000_000_000).rounded(.up))
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + .nanoseconds(max(1, delayNs))
                ) {
                    cont.resume()
                }
            }
        }
    }
}

private final class SerialSocketWorker: @unchecked Sendable {
    private struct ResponseEnvelope: Decodable {
        let id: String?
        let method: String?
        let code: Int?
    }

    private static let maxAbandonedIDs = 1024
    private static let abandonedTTL: TimeInterval = 120.0

    private let queue = DispatchQueue(label: "NativeCore.CoreSession.io")
    private let fdLock = NSLock()
    private var fd: Int32
    private let maxFrameBytes: Int
    private let closedFlag = AtomicFlag()
    private var readBuffer = Data()
    private var abandonedIDs: [String: TimeInterval] = [:]

    init(fd: Int32, maxFrameBytes: Int) {
        self.fd = fd
        self.maxFrameBytes = maxFrameBytes
    }

    deinit {
        closeFDLocked()
    }

    func performRPC(frame: Data, expectedID: String, expectedMethod: String, timeout: TimeInterval) async throws -> Data {
        let cancelFlag = AtomicFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    do {
                        let data = try self.runRPCSync(
                            frame: frame,
                            expectedID: expectedID,
                            expectedMethod: expectedMethod,
                            timeout: timeout,
                            cancelFlag: cancelFlag
                        )
                        cont.resume(returning: data)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.set()
        }
    }

    func performBatchRPC(
        items: [(id: String, frame: Data)],
        expectedMethod: String,
        timeout: TimeInterval,
        onResult: (@Sendable (Int, Result<Data, CoreSessionError>) -> Void)?
    ) async throws -> [Result<Data, CoreSessionError>] {
        let cancelFlag = AtomicFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    do {
                        let data = try self.runBatchRPCSync(
                            items: items,
                            expectedMethod: expectedMethod,
                            timeout: timeout,
                            cancelFlag: cancelFlag,
                            onResult: onResult
                        )
                        cont.resume(returning: data)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.set()
        }
    }

    func closeAsync() async {
        closedFlag.set()
        shutdownSocket()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.closeFDLocked()
                cont.resume()
            }
        }
    }

    func closeSyncForDeinit() {
        closedFlag.set()
        shutdownSocket()
        queue.async { self.closeFDLocked() }
    }

    private func shutdownSocket() {
        fdLock.lock()
        if fd >= 0 { _ = Darwin.shutdown(fd, SHUT_RDWR) }
        fdLock.unlock()
    }

    private func closeFDLocked() {
        fdLock.lock()
        let current = fd
        fd = -1
        fdLock.unlock()
        if current >= 0 { Darwin.close(current) }
    }

    private func markAbandoned(_ id: String) {
        let now = ProcessInfo.processInfo.systemUptime
        abandonedIDs[id] = now
        pruneAbandonedIfNeeded(now: now)
    }

    private func markAbandoned<S: Sequence>(_ ids: S) where S.Element == String {
        let now = ProcessInfo.processInfo.systemUptime
        for id in ids {
            abandonedIDs[id] = now
        }
        pruneAbandonedIfNeeded(now: now)
    }

    private func pruneAbandonedIfNeeded(now: TimeInterval) {
        guard abandonedIDs.count > Self.maxAbandonedIDs else { return }
        abandonedIDs = abandonedIDs.filter { now - $0.value < Self.abandonedTTL }
        if abandonedIDs.count > Self.maxAbandonedIDs {
            let excess = abandonedIDs.count - Self.maxAbandonedIDs
            let oldest = abandonedIDs.sorted { $0.value < $1.value }.prefix(excess)
            for (key, _) in oldest {
                abandonedIDs.removeValue(forKey: key)
            }
        }
    }

    private func runRPCSync(
        frame: Data,
        expectedID: String,
        expectedMethod: String,
        timeout: TimeInterval,
        cancelFlag: AtomicFlag
    ) throws -> Data {
        guard !closedFlag.value, fd >= 0 else { throw CoreSessionError.closed }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        try writeAll(frame, method: expectedMethod, timeout: timeout, deadline: deadline, cancelFlag: cancelFlag)

        let decoder = JSONDecoder()
        do {
            while true {
                let line = try readLine(method: expectedMethod, timeout: timeout, deadline: deadline, cancelFlag: cancelFlag)
                guard !line.isEmpty, String(bytes: line, encoding: .utf8) != nil else {
                    throw CoreSessionError.invalidResponse("Empty or invalid UTF-8 frame")
                }
                let envelope: ResponseEnvelope
                do {
                    envelope = try decoder.decode(ResponseEnvelope.self, from: line)
                } catch {
                    throw CoreSessionError.invalidResponse("Malformed JSON: \(error.localizedDescription)")
                }
                if let id = envelope.id, abandonedIDs.removeValue(forKey: id) != nil {
                    continue
                }
                guard let method = envelope.method, !method.isEmpty else {
                    throw CoreSessionError.invalidResponse("Missing response method")
                }
                if method == "message" && (envelope.id == nil || envelope.id == "" || envelope.id != expectedID) {
                    continue
                }
                guard envelope.id == expectedID else {
                    throw CoreSessionError.invalidResponse("Response id '\(envelope.id ?? "")' did not match '\(expectedID)'")
                }
                guard method == expectedMethod else {
                    throw CoreSessionError.invalidResponse("Response method '\(method)' did not match '\(expectedMethod)'")
                }
                guard let code = envelope.code else {
                    throw CoreSessionError.invalidResponse("Response missing integer code")
                }
                if code != 0 {
                    throw CoreSessionError.rpcFailed(method: method, code: code, response: line)
                }
                return line
            }
        } catch is CancellationError {
            markAbandoned(expectedID)
            throw CancellationError()
        }
    }

    private func runBatchRPCSync(
        items: [(id: String, frame: Data)],
        expectedMethod: String,
        timeout: TimeInterval,
        cancelFlag: AtomicFlag,
        onResult: (@Sendable (Int, Result<Data, CoreSessionError>) -> Void)?
    ) throws -> [Result<Data, CoreSessionError>] {
        guard !closedFlag.value, fd >= 0 else { throw CoreSessionError.closed }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var pending: [String: Int] = [:]
        pending.reserveCapacity(items.count)

        do {
            for (index, item) in items.enumerated() {
                try writeAll(item.frame, method: expectedMethod, timeout: timeout, deadline: deadline, cancelFlag: cancelFlag)
                pending[item.id] = index
            }

            var results: [Result<Data, CoreSessionError>?] = Array(repeating: nil, count: items.count)
            let decoder = JSONDecoder()
            while !pending.isEmpty {
                let line = try readLine(method: expectedMethod, timeout: timeout, deadline: deadline, cancelFlag: cancelFlag)
                guard !line.isEmpty, String(bytes: line, encoding: .utf8) != nil else {
                    throw CoreSessionError.invalidResponse("Empty or invalid UTF-8 frame")
                }
                let envelope: ResponseEnvelope
                do {
                    envelope = try decoder.decode(ResponseEnvelope.self, from: line)
                } catch {
                    throw CoreSessionError.invalidResponse("Malformed JSON: \(error.localizedDescription)")
                }
                if let id = envelope.id, abandonedIDs.removeValue(forKey: id) != nil {
                    continue
                }
                guard let method = envelope.method, !method.isEmpty else {
                    throw CoreSessionError.invalidResponse("Missing response method")
                }
                if method == "message" && (envelope.id == nil || envelope.id == "" || pending[envelope.id ?? ""] == nil) {
                    continue
                }
                guard let id = envelope.id, let index = pending.removeValue(forKey: id) else {
                    throw CoreSessionError.invalidResponse("Unexpected batch response id '\(envelope.id ?? "")'")
                }
                guard method == expectedMethod else {
                    throw CoreSessionError.invalidResponse("Response method '\(method)' did not match '\(expectedMethod)'")
                }
                guard let code = envelope.code else {
                    throw CoreSessionError.invalidResponse("Response missing integer code")
                }
                let outcome: Result<Data, CoreSessionError>
                if code != 0 {
                    outcome = .failure(.rpcFailed(method: method, code: code, response: line))
                } else {
                    outcome = .success(line)
                }
                results[index] = outcome
                onResult?(index, outcome)
            }
            return results.map { $0 ?? .failure(.invalidResponse("Missing batch response")) }
        } catch is CancellationError {
            if !pending.isEmpty {
                markAbandoned(pending.keys)
            }
            throw CancellationError()
        }
    }

    private func writeAll(_ data: Data, method: String, timeout: TimeInterval, deadline: TimeInterval, cancelFlag: AtomicFlag) throws {
        var offset = 0
        while offset < data.count {
            // Once bytes of a frame are written, finish writing the full frame so cancellation
            // never leaves a half-written JSON line on the Unix stream socket.
            let activeCancelFlag: AtomicFlag? = offset == 0 ? cancelFlag : nil
            try checkDeadline(deadline, method: method, timeout: timeout, cancelFlag: activeCancelFlag)
            let written: Int = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written == 0 {
                if closedFlag.value { throw CoreSessionError.closed }
                throw CoreSessionError.disconnected("Write returned 0 bytes")
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                try waitPoll(events: Int16(POLLOUT), method: method, timeout: timeout, deadline: deadline, cancelFlag: activeCancelFlag)
                continue
            }
            if closedFlag.value { throw CoreSessionError.closed }
            throw CoreSessionError.disconnected("Write failed: \(posixError(err))")
        }
    }

    private func readLine(method: String, timeout: TimeInterval, deadline: TimeInterval, cancelFlag: AtomicFlag) throws -> Data {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            try checkDeadline(deadline, method: method, timeout: timeout, cancelFlag: cancelFlag)
            if let line = try popBufferedLine() { return line }
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                readBuffer.append(chunk, count: bytesRead)
                continue
            }
            if bytesRead == 0 {
                if closedFlag.value { throw CoreSessionError.closed }
                throw CoreSessionError.disconnected(nil)
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                try waitPoll(events: Int16(POLLIN), method: method, timeout: timeout, deadline: deadline, cancelFlag: cancelFlag)
                continue
            }
            if closedFlag.value { throw CoreSessionError.closed }
            throw CoreSessionError.disconnected("Read failed: \(posixError(err))")
        }
    }

    private func popBufferedLine() throws -> Data? {
        if let nl = readBuffer.firstIndex(of: 0x0A) {
            var end = nl
            if end > readBuffer.startIndex && readBuffer[readBuffer.index(before: end)] == 0x0D {
                end = readBuffer.index(before: end)
            }
            let length = end - readBuffer.startIndex
            guard length <= maxFrameBytes else {
                readBuffer.removeAll(keepingCapacity: false)
                throw CoreSessionError.frameTooLarge(maxBytes: maxFrameBytes)
            }
            let line = Data(readBuffer[readBuffer.startIndex..<end])
            let next = readBuffer.index(after: nl)
            readBuffer = next < readBuffer.endIndex ? Data(readBuffer[next..<readBuffer.endIndex]) : Data()
            return line
        }
        if readBuffer.count > maxFrameBytes {
            readBuffer.removeAll(keepingCapacity: false)
            throw CoreSessionError.frameTooLarge(maxBytes: maxFrameBytes)
        }
        return nil
    }

    private func waitPoll(events: Int16, method: String, timeout: TimeInterval, deadline: TimeInterval, cancelFlag: AtomicFlag?) throws {
        try checkState(cancelFlag: cancelFlag)
        let remainingMs = Int32(((deadline - ProcessInfo.processInfo.systemUptime) * 1000.0).rounded(.up))
        guard remainingMs > 0 else {
            throw CoreSessionError.requestTimedOut(method: method, timeout: timeout)
        }
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        let rc = Darwin.poll(&pfd, 1, min(remainingMs, 20))
        if rc < 0 && errno != EINTR {
            if closedFlag.value { throw CoreSessionError.closed }
            throw CoreSessionError.disconnected("poll() failed: \(posixError(errno))")
        }
    }

    private func checkDeadline(_ deadline: TimeInterval, method: String, timeout: TimeInterval, cancelFlag: AtomicFlag?) throws {
        try checkState(cancelFlag: cancelFlag)
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            throw CoreSessionError.requestTimedOut(method: method, timeout: timeout)
        }
    }

    private func checkState(cancelFlag: AtomicFlag?) throws {
        if closedFlag.value || fd < 0 { throw CoreSessionError.closed }
        if cancelFlag?.value == true { throw CancellationError() }
    }
}
