import Foundation

public struct CoreEngine: Sendable {
    private let session: CoreSession

    static func bundledGeoData(for executable: URL) -> URL? {
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension == "app" else { return nil }
        return contents.appendingPathComponent("Resources/GeoData", isDirectory: true)
    }

    // Mihomo may replace these files. Each candidate gets its own writable copies
    // before configuration, even when TUN will use the separate installed core.
    static func prepareGeoData(from source: URL, in home: URL) throws {
        for name in ["GeoSite.dat", "GeoIP.dat", "geoip.metadb", "ASN.mmdb"] {
            let file = source.appendingPathComponent(name)
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink == false, (values?.fileSize ?? 0) > 0 else {
                throw EngineError.missingGeoData(name)
            }
            try FileManager.default.copyItem(at: file, to: home.appendingPathComponent(name))
        }
    }

    public struct Proxy: Decodable, Sendable {
        public let name: String
        public let type: String
        public let now: String?
        public let all: [String]?
    }

    public struct Traffic: Decodable, Equatable, Sendable {
        public let up: Int64
        public let down: Int64

        public init(up: Int64, down: Int64) {
            self.up = up
            self.down = down
        }
    }

    public struct Connection: Decodable, Identifiable, Sendable {
        public struct Metadata: Decodable, Sendable {
            public let network: String?
            public let host: String?
            public let destinationIP: String?
            public let destinationPort: String?
            public let process: String?
            public let processPath: String?
        }

        public let id: String
        public let metadata: Metadata
        public let chains: [String]?
        public let rule: String?
        public let rulePayload: String?
        public let upload: Int64?
        public let download: Int64?
        public let start: String?

        public var displayHost: String {
            let h = (metadata.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !h.isEmpty { return h }
            let ip = (metadata.destinationIP ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return ip.isEmpty ? "Неизвестный адрес" : ip
        }

        public var isDirect: Bool {
            guard let first = chains?.first?.uppercased() else { return false }
            return first == "DIRECT"
        }

        public var isRejected: Bool {
            guard let first = chains?.first?.uppercased() else { return false }
            return first.hasPrefix("REJECT")
        }
    }

    public static func launch(executable: URL, homeDirectory: URL, existingTunnelCore: Bool = false, parseOnly: Bool = false) async throws -> Self {
        if !parseOnly, let source = bundledGeoData(for: executable) {
            try prepareGeoData(from: source, in: homeDirectory)
        }
        let session: CoreSession
        if existingTunnelCore {
            session = try await CoreSession.launchVerifiedInstalledCore(matching: executable, homeDirectory: homeDirectory)
        } else {
            session = try await CoreSession.launch(executable: executable, homeDirectory: homeDirectory)
        }
        let engine = Self(session: session)
        do {
            let payload = try json(["home-dir": homeDirectory.path, "version": 1])
            let initialized: Bool = try await engine.call("initClash", payload: payload)
            guard initialized else { throw EngineError.initializationRejected }
            return engine
        } catch {
            await session.close()
            throw error
        }
    }

    public func configure(_ jsonData: Data, selected: [String: String] = [:]) async throws {
        let config = try JSONSerialization.jsonObject(with: jsonData)
        guard let config = config as? [String: Any] else { throw EngineError.invalidConfig }
        let payload = try Self.json(["config": config, "selected-map": selected])
        let error: String = try await call("setupConfig", payload: payload, timeout: 45)
        guard error.isEmpty else { throw EngineError.configurationRejected(error) }
    }

    public func profileJSON(at localCopy: URL) async throws -> Data {
        let response = try await session.request("getConfig", payload: localCopy.path, timeout: 30)
        let envelope = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        guard let config = envelope?["data"] as? [String: Any] else { throw EngineError.invalidConfig }
        return try JSONSerialization.data(withJSONObject: config)
    }

    public func proxies() async throws -> [String: Proxy] {
        try await call("getProxies")
    }

    public func select(proxy: String, in group: String) async throws {
        let payload = try Self.json(["proxy-name": proxy, "group-name": group])
        let error: String = try await call("changeProxy", payload: payload)
        guard error.isEmpty else { throw EngineError.selectionRejected(error) }
    }

    public func setListenersEnabled(_ enabled: Bool) async throws {
        let acknowledged: Bool = try await call(enabled ? "startListener" : "stopListener", timeout: 15)
        guard acknowledged else { throw EngineError.listenerChangeRejected }
    }

    public func setMode(_ mode: String) async throws {
        try await update(["mode": mode])
    }

    func setMixedPort(_ port: UInt16) async throws {
        try await update(["mixed-port": Int(port)])
    }

    private func update(_ fields: [String: Any]) async throws {
        let result: String = try await call("updateConfig", payload: Self.json(fields), timeout: 15)
        guard result.isEmpty else { throw EngineError.configurationRejected(result) }
    }

    public func delay(proxy: String, url: String) async throws -> Int? {
        let payload = try Self.json(["proxy-name": proxy, "test-url": url, "timeout": 4_000])
        let reply: String = try await call("asyncTestDelay", payload: payload)
        let delay = try JSONDecoder().decode(Delay.self, from: Data(reply.utf8)).value
        return delay > 0 ? delay : nil
    }

    public func delays(
        proxies: [String],
        url: String,
        concurrency: Int = 16,
        onResult: (@Sendable (String, Int?) -> Void)? = nil
    ) async throws -> [String: Int?] {
        guard !proxies.isEmpty else { return [:] }
        let batchSize = max(1, min(concurrency, 32))
        var results: [String: Int?] = [:]
        results.reserveCapacity(proxies.count)

        var start = 0
        while start < proxies.count {
            try Task.checkCancellation()
            let end = min(start + batchSize, proxies.count)
            let batch = Array(proxies[start..<end])
            let payloads = try batch.map { name in
                try Self.json(["proxy-name": name, "test-url": url, "timeout": 4_000])
            }
            let responses = try await session.requestBatch(
                "asyncTestDelay",
                payloads: payloads,
                timeout: 10.0
            ) { index, result in
                guard index < batch.count else { return }
                let value = Self.decodeDelay(from: result)
                onResult?(batch[index], value)
            }
            for (index, result) in responses.enumerated() {
                results[batch[index]] = Self.decodeDelay(from: result)
            }
            start = end
        }
        return results
    }

    private static func decodeDelay(from result: Result<Data, CoreSessionError>) -> Int? {
        guard case .success(let data) = result else { return nil }
        return decodeDelay(from: data)
    }

    private static func decodeDelay(from data: Data) -> Int? {
        guard let reply = try? JSONDecoder().decode(Reply<String>.self, from: data).data,
              let value = try? JSONDecoder().decode(Delay.self, from: Data(reply.utf8)).value else {
            return nil
        }
        return value > 0 ? value : nil
    }

    public func connections() async throws -> [Connection] {
        let payload: String = try await call("getConnections")
        return try JSONDecoder().decode(ConnectionSnapshot.self, from: Data(payload.utf8)).connections ?? []
    }

    public func traffic() async throws -> Traffic {
        let payload: String = try await call("getTraffic")
        guard !payload.isEmpty else { return Traffic(up: 0, down: 0) }
        return try JSONDecoder().decode(Traffic.self, from: Data(payload.utf8))
    }

    @discardableResult
    public func closeConnection(_ id: String) async throws -> Bool {
        try await call("closeConnection", payload: id)
    }

    @discardableResult
    public func closeConnections() async throws -> Bool {
        try await call("closeConnections")
    }

    @discardableResult
    public func resetConnections() async throws -> Bool {
        try await call("resetConnections")
    }

    public func close() async {
        await session.close()
    }

    private struct Reply<Value: Decodable>: Decodable {
        let data: Value
    }

    private struct Delay: Decodable {
        let value: Int
    }

    private struct ConnectionSnapshot: Decodable {
        let connections: [Connection]?
    }

    private func call<Value: Decodable>(_ method: String, payload: String? = nil, timeout: TimeInterval = 5) async throws -> Value {
        let data = try await session.request(method, payload: payload, timeout: timeout)
        return try JSONDecoder().decode(Reply<Value>.self, from: data).data
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private enum EngineError: LocalizedError {
        case initializationRejected, invalidConfig, listenerChangeRejected, configurationRejected(String), selectionRejected(String)
        case missingGeoData(String)

        var errorDescription: String? {
            switch self {
            case .missingGeoData(let name): return "В приложении отсутствует или повреждён файл \(name). Переустановите CustomVPN."
            case .initializationRejected: return "Mihomo не подтвердил запуск"
            case .invalidConfig: return "Нужен JSON-объект конфигурации Mihomo"
            case .listenerChangeRejected: return "Mihomo не подтвердил изменение состояния портов"
            case .configurationRejected(let reason): return "Mihomo отклонил конфигурацию: \(reason)"
            case .selectionRejected(let reason): return "Mihomo отклонил выбор: \(reason)"
            }
        }
    }
}
