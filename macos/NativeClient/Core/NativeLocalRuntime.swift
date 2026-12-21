import Darwin
import Foundation

public actor NativeLocalRuntime {
    private let executable: URL
    private let directory: URL
    private let tunnelRoutesProvider: @Sendable (String?) async -> Set<String>
    private let verifyPortProvider: @Sendable (UInt16) async -> Bool
    private let interfaceExistsProvider: @Sendable (String) -> Bool
    private let useVerifiedTunnelCore: Bool
    private let tunnelPollIntervalNs: UInt64
    private var providerCache: URL { directory.appendingPathComponent("provider-cache", isDirectory: true) }
    private var engine: CoreEngine?
    private var engineHome: URL?
    private var providerPaths: Set<String> = []
    private var port: UInt16?
    private var tunnelInterface: String?
    private var currentOutboundInterface: String?
    private var busy = false
    private var closed = false
    private var revision = 0

    internal var activeTunnelInterface: String? { tunnelInterface }

    public init(executable: URL, directory: URL) {
        self.init(
            executable: executable,
            directory: directory,
            tunnelRoutesProvider: { await Self.tunnelRoutes(until: $0) },
            verifyPortProvider: { port in await Task.detached { LoopbackProxy.confirmsSOCKS(port: port) }.value },
            interfaceExistsProvider: { if_nametoindex($0) != 0 },
            useVerifiedTunnelCore: true,
            tunnelPollIntervalNs: 100_000_000
        )
    }

    internal init(
        executable: URL,
        directory: URL,
        tunnelRoutesProvider: @escaping @Sendable (String?) async -> Set<String>,
        verifyPortProvider: @escaping @Sendable (UInt16) async -> Bool,
        interfaceExistsProvider: @escaping @Sendable (String) -> Bool = { if_nametoindex($0) != 0 },
        useVerifiedTunnelCore: Bool = true,
        tunnelPollIntervalNs: UInt64 = 100_000_000
    ) {
        self.executable = executable
        self.directory = directory
        self.tunnelRoutesProvider = tunnelRoutesProvider
        self.verifyPortProvider = verifyPortProvider
        self.interfaceExistsProvider = interfaceExistsProvider
        self.useVerifiedTunnelCore = useVerifiedTunnelCore
        self.tunnelPollIntervalNs = tunnelPollIntervalNs
    }

    public func replace(
        configuration: Data,
        selected: [String: String] = [:],
        useTunnel: Bool = false,
        importedProviderCache: URL? = nil,
        outboundInterface: String? = nil,
        activate: (@Sendable (_ newPort: UInt16, _ previousPort: UInt16?) async throws -> Void)? = nil
    ) async throws -> UInt16 {
        guard !closed, !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        let candidateRevision = revision

        // setupConfig may bind immediately. Prepare a replacement on port zero
        // while the current listener still serves the system proxy.
        let nextPort = try port ?? LoopbackProxy.freePort()
        let nextProviderPaths = try NativeProviderCache.paths(from: configuration)

        // When keeping the same tunnel mode and outbound interface on a live core,
        // validate on an unprivileged scratch core first and then reload in-place
        // so macOS TUN routes never drop during reconfiguration.
        if let existingEngine = engine,
           let existingHome = engineHome,
           let existingPort = port,
           (tunnelInterface != nil) == useTunnel,
           currentOutboundInterface == outboundInterface {
            let scoped = try Self.isolatedConfiguration(configuration, port: existingPort,
                                                        tunnel: useTunnel, outboundInterface: outboundInterface)
            let validation = try Self.isolatedConfiguration(configuration, port: 0,
                                                            tunnel: false, outboundInterface: outboundInterface)
            try await validateCandidate(
                validation,
                selected: selected,
                providerPaths: nextProviderPaths,
                sources: [Self.providerFolder(existingHome), providerCache, importedProviderCache].compactMap { $0 }
            )
            try Task.checkCancellation()
            guard !closed, revision == candidateRevision else { throw CancellationError() }
            let missingProviders = nextProviderPaths.filter {
                !FileManager.default.fileExists(atPath: Self.providerFolder(existingHome).appendingPathComponent($0).path)
            }
            if !missingProviders.isEmpty {
                try NativeProviderCache.copy(
                    missingProviders,
                    from: [providerCache, importedProviderCache].compactMap { $0 },
                    into: Self.providerFolder(existingHome)
                )
            }
            do {
                try await existingEngine.configure(scoped, selected: selected)
                try Task.checkCancellation()
                guard !closed, revision == candidateRevision else { throw CancellationError() }
                _ = try? await existingEngine.closeConnections()
                if useTunnel { _ = try? await existingEngine.resetConnections() }
                let listenerHealthy = await verify(existingPort)
                let tunnelHealthy: Bool
                if let iface = tunnelInterface, interfaceExistsProvider(iface) {
                    let routes = await tunnelRoutesProvider(iface)
                    tunnelHealthy = routes.contains(iface)
                } else {
                    tunnelHealthy = tunnelInterface == nil
                }
                try Task.checkCancellation()
                guard !closed, revision == candidateRevision else { throw CancellationError() }
                if listenerHealthy && tunnelHealthy {
                    providerPaths = nextProviderPaths
                    return existingPort
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch CoreSessionError.closed {
                if closed || revision != candidateRevision { throw CancellationError() }
                throw CoreSessionError.closed
            } catch CoreSessionError.requestInFlight {
                throw CoreSessionError.requestInFlight
            } catch {
                // Fall through to full core replacement only when in-place configure itself failed
                // and the runtime is still active on the same revision.
                try Task.checkCancellation()
                guard !closed, revision == candidateRevision else { throw CancellationError() }
            }
        }

        try Task.checkCancellation()
        guard !closed, revision == candidateRevision else { throw CancellationError() }

        let scoped = try Self.isolatedConfiguration(configuration, port: port == nil ? nextPort : 0,
                                                    tunnel: useTunnel, outboundInterface: outboundInterface)
        if useTunnel, tunnelInterface == nil, !((await tunnelRoutesProvider(nil)).isEmpty) { throw Failure.otherTunnel }
        try Task.checkCancellation()
        guard !closed, revision == candidateRevision else { throw CancellationError() }
        let home = try makeHome()
        var candidate: CoreEngine?
        var previousPaused = false
        do {
            let sources = [engineHome.map(Self.providerFolder), providerCache, importedProviderCache].compactMap { $0 }
            try NativeProviderCache.copy(nextProviderPaths, from: sources, into: Self.providerFolder(home))
            let nextEngine = try await CoreEngine.launch(
                executable: executable,
                homeDirectory: home,
                existingTunnelCore: useTunnel && useVerifiedTunnelCore
            )
            candidate = nextEngine
            try await nextEngine.configure(scoped, selected: selected)
            try Task.checkCancellation()
            guard !closed, revision == candidateRevision else { throw CancellationError() }
            if let engine {
                try await nextEngine.setMixedPort(nextPort)
                try Task.checkCancellation()
                guard !closed, revision == candidateRevision else { throw CancellationError() }
                try await engine.setListenersEnabled(false)
                previousPaused = true
            }
            try Task.checkCancellation()
            guard !closed, revision == candidateRevision else { throw CancellationError() }
            let before = useTunnel ? await tunnelRoutesProvider(nil) : []
            try Task.checkCancellation()
            guard !closed, revision == candidateRevision else { throw CancellationError() }
            try await nextEngine.setListenersEnabled(true)
            guard await verify(nextPort) else { throw Failure.listenerUnavailable }
            var nextInterface: String?
            if useTunnel {
                for _ in 0..<12 {
                    nextInterface = (await tunnelRoutesProvider(nil)).subtracting(before).sorted().first
                    if nextInterface != nil { break }
                    try await Task.sleep(nanoseconds: tunnelPollIntervalNs)
                }
                guard nextInterface != nil else { throw Failure.tunnelUnavailable }
            }
            try Task.checkCancellation()
            guard !closed, revision == candidateRevision else { throw CancellationError() }
            if nextPort != port, let activate { try await activate(nextPort, port) }
            guard !closed, revision == candidateRevision else { throw CancellationError() }
            let previous = engine
            let previousHome = engineHome
            let previousPaths = providerPaths
            engine = nextEngine
            engineHome = home
            providerPaths = nextProviderPaths
            port = nextPort
            tunnelInterface = nextInterface
            currentOutboundInterface = outboundInterface
            await dispose(previous, home: previousHome, saveProviderPaths: previousPaths)
            return nextPort
        } catch {
            if useTunnel, let candidate {
                await Task.detached { try? await candidate.setListenersEnabled(false) }.value
            }
            await dispose(candidate, home: home)
            if previousPaused, !closed, revision == candidateRevision, let previousEngine = engine {
                let previousTunnel = tunnelInterface
                let rollbackBefore = previousTunnel != nil ? await tunnelRoutesProvider(nil) : []
                await Task.detached { try? await previousEngine.setListenersEnabled(true) }.value
                if let previousTunnel {
                    tunnelInterface = await waitForRollbackTunnelInterface(
                        excluding: rollbackBefore,
                        preferred: previousTunnel
                    )
                }
            }
            throw error
        }
    }

    public func readProfiles(at files: [URL]) async throws -> [Data] {
        guard !closed else { throw Failure.busy }
        let home = try makeHome()
        var parser: CoreEngine?
        do {
            let engine = try await CoreEngine.launch(executable: executable, homeDirectory: home, parseOnly: true)
            parser = engine
            var data: [Data] = []
            for file in files {
                try Task.checkCancellation()
                data.append(try await engine.profileJSON(at: file))
            }
            await dispose(parser, home: home)
            return data
        } catch {
            await dispose(parser, home: home)
            throw error
        }
    }

    public func proxies() async throws -> [String: CoreEngine.Proxy] {
        guard let engine, !busy else { return [:] }
        return try await engine.proxies()
    }

    public func select(proxy: String, in group: String) async throws {
        guard let engine, !busy else { throw Failure.busy }
        try await engine.select(proxy: proxy, in: group)
    }

    public func delay(proxy: String, url: String) async throws -> Int? {
        guard let engine, !busy else { throw Failure.busy }
        return try await engine.delay(proxy: proxy, url: url)
    }

    public func delays(
        proxies: [String],
        url: String,
        concurrency: Int = 16,
        onResult: (@Sendable (String, Int?) -> Void)? = nil
    ) async throws -> [String: Int?] {
        guard let engine, !busy else { throw Failure.busy }
        return try await engine.delays(proxies: proxies, url: url, concurrency: concurrency, onResult: onResult)
    }

    public func connections() async throws -> [CoreEngine.Connection] {
        guard let engine, !busy else { return [] }
        return try await engine.connections()
    }

    public func traffic() async throws -> CoreEngine.Traffic {
        guard let engine, !busy else { return CoreEngine.Traffic(up: 0, down: 0) }
        return try await engine.traffic()
    }

    public func closeConnection(_ id: String) async throws {
        guard let engine, !busy else { throw Failure.busy }
        try await engine.closeConnection(id)
    }

    @discardableResult
    public func closeConnections() async throws -> Bool {
        guard let engine, !busy else { return false }
        return try await engine.closeConnections()
    }

    public func activePort(checkTunnelRoutes: Bool = true) async -> UInt16? {
        guard let port else { return nil }
        if let tunnelInterface {
            guard interfaceExistsProvider(tunnelInterface) else { return nil }
            if checkTunnelRoutes, !(await tunnelRoutesProvider(tunnelInterface)).contains(tunnelInterface) { return nil }
        }
        guard await verify(port), self.port == port else { return nil }
        return port
    }

    public func stop() async {
        revision += 1
        let previous = engine
        let previousHome = engineHome
        let previousProviderPaths = providerPaths
        engine = nil
        engineHome = nil
        providerPaths = []
        port = nil
        tunnelInterface = nil
        currentOutboundInterface = nil
        try? await previous?.setListenersEnabled(false)
        await dispose(previous, home: previousHome, saveProviderPaths: previousProviderPaths)
    }

    public func shutdown() async {
        closed = true
        await stop()
    }

    private func verify(_ port: UInt16) async -> Bool {
        await verifyPortProvider(port)
    }

    private func waitForRollbackTunnelInterface(excluding before: Set<String>, preferred: String) async -> String? {
        for attempt in 0..<12 {
            let current = await tunnelRoutesProvider(nil)
            let added = current.subtracting(before)
            if added.contains(preferred) { return preferred }
            if let firstAdded = added.sorted().first { return firstAdded }
            if current.contains(preferred) { return preferred }
            if attempt < 11 {
                await Self.uncancellableSleep(nanoseconds: tunnelPollIntervalNs)
            }
        }
        let finalRoutes = await tunnelRoutesProvider(nil)
        if finalRoutes.contains(preferred) { return preferred }
        return finalRoutes.subtracting(before).sorted().first ?? finalRoutes.sorted().first
    }

    private static func uncancellableSleep(nanoseconds: UInt64) async {
        guard nanoseconds > 0 else { return }
        let delayNs = Int(min(nanoseconds, UInt64(Int.max)))
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .nanoseconds(delayNs)
            ) {
                cont.resume()
            }
        }
    }

    private func validateCandidate(
        _ scoped: Data,
        selected: [String: String],
        providerPaths: Set<String>,
        sources: [URL]
    ) async throws {
        let home = try makeHome()
        var candidate: CoreEngine?
        do {
            try NativeProviderCache.copy(providerPaths, from: sources, into: Self.providerFolder(home))
            let engine = try await CoreEngine.launch(executable: executable, homeDirectory: home, existingTunnelCore: false)
            candidate = engine
            try await engine.configure(scoped, selected: selected)
            await dispose(candidate, home: home)
        } catch {
            await dispose(candidate, home: home)
            throw error
        }
    }

    private func dispose(_ engine: CoreEngine?, home: URL?, saveProviderPaths: Set<String> = []) async {
        await engine?.close()
        if let home {
            try? NativeProviderCache.copy(saveProviderPaths, from: [Self.providerFolder(home)], into: providerCache)
            try? FileManager.default.removeItem(at: home)
        }
    }

    private static func providerFolder(_ home: URL) -> URL {
        home.appendingPathComponent(NativeProviderCache.path, isDirectory: true)
    }

    private func makeHome() throws -> URL {
        let home = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return home
    }

    static func isolatedConfiguration(_ data: Data, port: UInt16, tunnel: Bool = false, outboundInterface: String? = nil) throws -> Data {
        guard var config = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidProfile }
        for key in ["port", "socks-port", "redir-port", "tproxy-port"] { config[key] = 0 }
        for key in ["external-controller", "external-controller-tls", "external-controller-unix", "external-controller-pipe", "external-ui", "external-ui-url", "ss-config", "vmess-config", "interface-name"] { config[key] = "" }
        if let outboundInterface {
            guard !tunnel, if_nametoindex(outboundInterface) != 0 else { throw Failure.invalidProfile }
            config["interface-name"] = outboundInterface
        }
        for key in ["listeners", "authentication", "skip-auth-prefixes", "lan-disallowed-ips"] { config[key] = [] }
        config["lan-allowed-ips"] = ["127.0.0.1/32"]
        config["bind-address"] = "127.0.0.1"
        config["allow-lan"] = false
        config["mixed-port"] = Int(port)
        if tunnel {
            // TUN uses the internal resolver. Never expose a profile's DNS listener on the LAN.
            if var dns = config["dns"] as? [String: Any] {
                if let listen = dns["listen"] as? String, !listen.isEmpty {
                    if let separator = listen.lastIndex(of: ":"), let port = UInt16(listen[listen.index(after: separator)...]) {
                        dns["listen"] = "127.0.0.1:\(port)"
                    } else {
                        dns.removeValue(forKey: "listen")
                    }
                }
                // Let DIRECT flows resolve via macOS system DNS (respecting local & WireGuard resolvers)
                // when sniffer overrides the destination to the sniffed domain name.
                if (dns["direct-nameserver"] as? [Any] ?? []).isEmpty {
                    dns["direct-nameserver"] = ["system://"]
                }
                config["dns"] = dns
            }
            var tun = config["tun"] as? [String: Any] ?? [:]
            tun["enable"] = true
            config["tun"] = tun
            // A LAN resolver may bypass TUN. Sniff HTTP hosts and TLS/QUIC SNI
            // and override destination so remote VPN proxies resolve domains in their
            // own region rather than dialing locally resolved / ISP-steered IPs.
            var sniffer = config["sniffer"] as? [String: Any] ?? [:]
            let mode = config["mode"] as? String ?? "rule"
            if (mode == "rule" || mode == "global"),
               sniffer["enable"] as? Bool != true,
               (sniffer["sniff"] as? [String: Any] ?? [:]).isEmpty,
               (sniffer["sniffing"] as? [String] ?? []).isEmpty {
                sniffer["enable"] = true
                sniffer["parse-pure-ip"] = true
                sniffer["override-destination"] = true
                sniffer["force-dns-mapping"] = true
                sniffer["skip-domain"] = ["Mijia Cloud", "+.push.apple.com", "+.local", "+.lan"]
                sniffer["sniff"] = [
                    "HTTP": ["ports": ["80", "8080-8880"]],
                    "TLS": ["ports": ["443", "8443", "5228"]],
                    "QUIC": ["ports": ["443", "8443"]],
                ]
                config["sniffer"] = sniffer
            }
        } else {
            config["tun"] = ["enable": false]
            config["dns"] = ["enable": false]
        }
        config["tuic-server"] = ["enable": false]
        return try JSONSerialization.data(withJSONObject: config)
    }

    private static func tunnelRoutes(until expected: String? = nil) async -> Set<String> {
        await Task.detached {
            let candidates = ["1.1.1.1", "8.8.8.8", "9.9.9.9"]
            var routes = Set<String>()
            for destination in candidates {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/sbin/route")
                process.arguments = ["-n", "get", destination]
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { continue }
                let response = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { continue }
                let fields = response.split(whereSeparator: \.isWhitespace)
                guard let prefix = fields.firstIndex(of: "interface:"), fields.indices.contains(prefix + 1),
                      fields[prefix + 1].hasPrefix("utun") else { continue }
                let name = String(fields[prefix + 1])
                routes.insert(name)
                if name == expected { break }
            }
            return routes
        }.value
    }

    private enum Failure: LocalizedError {
        case invalidProfile, listenerUnavailable, tunnelUnavailable, otherTunnel, busy

        var errorDescription: String? {
            switch self {
            case .invalidProfile: return "Профиль не содержит конфигурацию"
            case .listenerUnavailable: return "Mihomo не подтвердил локальный прокси"
            case .tunnelUnavailable: return "Новый TUN не появился в таблице маршрутов"
            case .otherTunnel: return "Другой VPN уже держит системный маршрут. Сначала остановите его"
            case .busy: return "Предыдущая операция ещё выполняется или ядро закрыто"
            }
        }
    }
}
