import Darwin
import Foundation

public actor NativeZapretControl {
    public struct Settings: Codable, Equatable, Sendable {
        public struct Site: Codable, Equatable, Sendable {
            public let host: String
            public let exact: Bool
            public let route: String

            public init(host: String, exact: Bool, route: String) {
                self.host = host
                self.exact = exact
                self.route = route
            }
        }

        public struct PortRange: Codable, Equatable, Sendable {
            public let first: Int
            public let last: Int

            public init(first: Int, last: Int) {
                self.first = first
                self.last = last
            }
        }

        public var enabled: Bool
        public let strategy: String
        public let ipset: String
        public let sites: [Site]
        public let customHosts: [String]
        public let udpBypassPorts: [PortRange]
        public let vpnServers: [String]

        public init(
            enabled: Bool,
            strategy: String,
            ipset: String,
            sites: [Site],
            customHosts: [String],
            udpBypassPorts: [PortRange],
            vpnServers: [String]
        ) {
            self.enabled = enabled
            self.strategy = strategy
            self.ipset = ipset
            self.sites = sites
            self.customHosts = customHosts
            self.udpBypassPorts = udpBypassPorts
            self.vpnServers = vpnServers
        }
    }

    public struct Status: Decodable, Equatable, Sendable {
        public let version: Int
        public let id: String
        public let state: String
        public let settings: Settings?
        public let error: String

        public func matches(_ requested: Settings) -> Bool {
            error.isEmpty && state == (requested.enabled ? "running" : "stopped") && settings == requested
        }

        private enum CodingKeys: String, CodingKey {
            case version, id, state, settings, error
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            version = try values.decode(Int.self, forKey: .version)
            guard version == 1 else { throw ControlError.unsupportedVersion(version) }
            id = try values.decode(String.self, forKey: .id)
            state = try values.decode(String.self, forKey: .state)
            settings = try values.decodeIfPresent(Settings.self, forKey: .settings)
            error = try values.decode(String.self, forKey: .error)
        }
    }

    public enum ControlError: LocalizedError, Equatable {
        case unsupportedVersion(Int)
        case rejected(String)
        case settingsNotApplied
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .unsupportedVersion: return "Несовместимая версия службы Zapret"
            case .rejected(let message): return message
            case .settingsNotApplied: return "Служба Zapret не применила запрошенные настройки"
            case .timedOut: return "Служба Zapret не подтвердила применение настроек"
            }
        }
    }

    private struct Request: Encodable {
        let version = 1
        let id = UUID().uuidString
        let settings: Settings
    }

    private let dataDirectory: URL
    private let statusFile: URL
    private let timeout: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var pending: Task<Void, any Error>?

    public init(dataDirectory: URL, statusFile: URL, timeout: TimeInterval = 30) {
        self.init(
            dataDirectory: dataDirectory,
            statusFile: statusFile,
            timeout: timeout,
            now: { ProcessInfo.processInfo.systemUptime },
            sleep: { try await Task.sleep(nanoseconds: $0) }
        )
    }

    init(
        dataDirectory: URL,
        statusFile: URL,
        timeout: TimeInterval,
        now: @escaping @Sendable () -> TimeInterval,
        sleep: @escaping @Sendable (UInt64) async throws -> Void
    ) {
        precondition(timeout.isFinite && timeout >= 0)
        self.dataDirectory = dataDirectory
        self.statusFile = statusFile
        self.timeout = timeout
        self.now = now
        self.sleep = sleep
    }

    public func readStatus() throws -> Status? {
        let data: Data
        do {
            data = try Data(contentsOf: statusFile)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(Status.self, from: data)
    }

    /// Once enqueued, an update keeps its place through acknowledgement or failure.
    public func apply(_ settings: Settings) async throws {
        try await enqueue(settings).value
    }

    public static func resolveVPNServerIPs(
        hosts: [String],
        preserving existing: [String] = [],
        lookup: (@Sendable (String) -> [String])? = nil
    ) -> [String] {
        let resolve = lookup ?? { systemIPv4Lookup($0) }
        var fresh = Set<String>()
        for host in hosts {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains(":") else { continue }
            var addr = in_addr()
            if trimmed.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 {
                if isPublicIPv4(trimmed) {
                    fresh.insert(trimmed)
                }
            } else {
                for ip in resolve(trimmed) where isPublicIPv4(ip) {
                    fresh.insert(ip)
                }
            }
        }
        let limit = 512
        let keptFresh = Array(fresh.sorted().prefix(limit))
        let remaining = limit - keptFresh.count
        guard remaining > 0 else { return keptFresh }
        var preserved = Set<String>()
        for candidate in existing where isPublicIPv4(candidate) && !fresh.contains(candidate) {
            preserved.insert(candidate)
        }
        let keptPreserved = Array(preserved.sorted().prefix(remaining))
        return (keptFresh + keptPreserved).sorted()
    }

    static func isPublicIPv4(_ value: String) -> Bool {
        var addr = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return false }
        let ip = UInt32(bigEndian: addr.s_addr)
        let b0 = (ip >> 24) & 0xff
        let b1 = (ip >> 16) & 0xff
        if b0 == 0 || b0 == 10 || b0 == 127 { return false }
        // Exclude Carrier-Grade NAT / Shared Address Space (RFC 6598, 100.64.0.0/10).
        if b0 == 100 && (64...127).contains(b1) { return false }
        if b0 == 169 && b1 == 254 { return false }
        if b0 == 172 && (16...31).contains(b1) { return false }
        if b0 == 192 && b1 == 168 { return false }
        // Exclude Mihomo FakeIP / RFC2544 benchmark range (198.18.0.0/15).
        if b0 == 198 && (b1 == 18 || b1 == 19) { return false }
        if b0 >= 224 { return false }
        return true
    }

    private static func systemIPv4Lookup(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else { return [] }
        defer { freeaddrinfo(head) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let current = cursor {
            if let sa = current.pointee.ai_addr {
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    addresses.append(String(cString: buffer))
                }
            }
            cursor = current.pointee.ai_next
        }
        return addresses
    }

    func enqueue(_ settings: Settings) -> Task<Void, any Error> {
        // Actor isolation alone allows another apply while polling is suspended.
        let previous = pending
        let next = Task {
            _ = await previous?.result
            try await exchange(settings)
        }
        pending = next
        return next
    }

    private func exchange(_ settings: Settings) async throws {
        let request = Request(settings: settings)
        let data = try JSONEncoder().encode(request)
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try data.write(to: dataDirectory.appendingPathComponent("control-request.json"), options: .atomic)

        let deadline = now() + timeout
        while now() < deadline {
            let current = try readStatus()
            let remaining = deadline - now()
            guard remaining > 0 else { break }
            if let current, current.id == request.id {
                guard current.error.isEmpty else { throw ControlError.rejected(current.error) }
                guard current.matches(settings) else { throw ControlError.settingsNotApplied }
                return
            }
            let delay = min(remaining, 0.1) * 1_000_000_000
            try await sleep(UInt64(delay.rounded(.up)))
        }
        throw ControlError.timedOut
    }
}
