import Foundation
import Security
import SystemConfiguration

public actor NativeSystemNetwork {
    public struct Proxy: Sendable {
        public let port: Int
        public let bypassDomains: [String]

        public init(port: Int, bypassDomains: [String] = []) {
            self.port = port
            self.bypassDomains = bypassDomains
        }
    }

    public struct Identity: Codable, Hashable, Sendable {
        public let serviceID: String
        public let adapter: String?

        public init(serviceID: String, adapter: String?) {
            self.serviceID = serviceID
            self.adapter = adapter
        }
    }

    public struct Service: Sendable {
        public let identity: Identity
        public let isEnabled: Bool

        public init(identity: Identity, isEnabled: Bool) {
            self.identity = identity
            self.isEnabled = isEnabled
        }
    }

    public enum Entity: String, Codable, Hashable, Sendable {
        case dns = "DNS"
        case proxies = "Proxies"
    }

    public enum Setting: String, CaseIterable, Codable, Hashable, Sendable {
        case dns, http, https, socks, bypass

        fileprivate var entity: Entity { self == .dns ? .dns : .proxies }

        fileprivate var keys: [String] {
            switch self {
            case .dns: return ["ServerAddresses"]
            case .http: return ["HTTPEnable", "HTTPProxy", "HTTPPort"]
            case .https: return ["HTTPSEnable", "HTTPSProxy", "HTTPSPort"]
            case .socks: return ["SOCKSEnable", "SOCKSProxy", "SOCKSPort"]
            case .bypass: return ["ExceptionsList"]
            }
        }
    }

    public struct Target: Hashable, Sendable {
        public let service: Identity
        public let setting: Setting
    }

    public struct RestoreReport: Equatable, Sendable {
        public fileprivate(set) var restored: [Target] = []
        public fileprivate(set) var changedExternally: [Target] = []
        public fileprivate(set) var unavailable: [Target] = []
    }

    public enum NetworkError: LocalizedError, Sendable {
        case invalidProxy
        case recoveryPending
        case noPrimaryService
        case noEnabledServices
        case invalidConfiguration(Target)
        case invalidJournal
        case authorizationFailed(Int32)
        case systemConfiguration(operation: String, status: Int)
        case applyFailed(cause: any Error, rollback: RestoreReport)
        case rollbackFailed(cause: any Error, rollback: any Error)

        public var errorDescription: String? {
            switch self {
            case .invalidProxy: return "Проверьте параметры системного прокси"
            case .recoveryPending: return "Предыдущие сетевые настройки ещё восстанавливаются"
            case .noPrimaryService: return "Не удалось определить основной сетевой сервис"
            case .noEnabledServices: return "Нет включённых сетевых сервисов"
            case .invalidConfiguration: return "macOS вернула несовместимые сетевые настройки"
            case .invalidJournal: return "Не удалось прочитать журнал восстановления сети"
            case .authorizationFailed(let status): return "macOS не выдала разрешение на изменение сети (\(status))"
            case .systemConfiguration(let operation, let status): return "macOS отклонила сетевую операцию \(operation) (\(status))"
            case .applyFailed(let cause, _): return cause.localizedDescription
            case .rollbackFailed(let cause, let rollback): return "\(cause.localizedDescription). Ошибка восстановления сети: \(rollback.localizedDescription)"
            }
        }
    }

    public protocol CommandExecutor: Sendable {
        /// Run synchronously under an exclusive preferences lock. Discard uncommitted changes on exit.
        func withLockedSession<T>(_ operation: (any CommandSession) throws -> T) throws -> T
    }

    public protocol CommandSession {
        // A session is valid only for the duration of withLockedSession.
        var locationID: String { get }
        var services: [Service] { get }
        func primaryService() throws -> Identity?
        func read(_ entity: Entity, serviceID: String) throws -> [String: Any]?
        func stage(_ configuration: [String: Any]?, for entity: Entity, serviceID: String) throws
        func commit() throws
        func activate() throws
    }

    public struct RecoveryStore: Sendable {
        public let load: @Sendable () throws -> Data?
        public let save: @Sendable (Data?) throws -> Void

        /// Use one private, durable store per installation. Replace atomically and clear on nil.
        public init(load: @escaping @Sendable () throws -> Data?, save: @escaping @Sendable (Data?) throws -> Void) {
            self.load = load
            self.save = save
        }
    }

    private let executor: any CommandExecutor
    private let recovery: RecoveryStore
    private static let appendedDNS = "1.1.1.1"
    private static let proxyHost = "127.0.0.1"
    private static let maxJournalBytes = 256 * 1024

    public init(executor: any CommandExecutor, recovery: RecoveryStore) {
        self.executor = executor
        self.recovery = recovery
    }

    /// New sessions own proxy settings only. Recovery must still understand old DNS journals.
    public func apply(proxy: Proxy) throws {
        try apply(appendDNS: false, proxy: proxy)
    }

    func apply(appendDNS: Bool, proxy: Proxy? = nil, dnsService: Identity? = nil) throws {
        guard appendDNS || proxy != nil else { return }
        if let proxy {
            guard Self.validPort(proxy.port), Self.validDomains(proxy.bypassDomains) else {
                throw NetworkError.invalidProxy
            }
        }

        var savedTransaction: UUID?
        do {
            try executor.withLockedSession { session in
                guard try recovery.load() == nil else { throw NetworkError.recoveryPending }
                let enabled = session.services.filter(\.isEnabled).map(\.identity)
                var entries: [Entry] = []
                if appendDNS {
                    guard let primary = try dnsService ?? session.primaryService(), primary.adapter != nil, enabled.contains(primary) else {
                        throw NetworkError.noPrimaryService
                    }
                    if let entry = try stageApply(.dns, to: primary, proxy: nil, in: session) {
                        entries.append(entry)
                    }
                }
                if let proxy {
                    guard !enabled.isEmpty else { throw NetworkError.noEnabledServices }
                    for service in enabled {
                        if let entry = try stageApply(.proxies, to: service, proxy: proxy, in: session) {
                            entries.append(entry)
                        }
                    }
                }
                guard !entries.isEmpty else { return }
                let transactionID = UUID()
                try save(Journal(version: 1, transactionID: transactionID, locationID: session.locationID, entries: entries))
                savedTransaction = transactionID
                try session.commit()
                try session.activate()
            }
        } catch {
            guard let savedTransaction else { throw error }
            let report: RestoreReport
            do {
                report = try restore(transactionID: savedTransaction)
            } catch let rollback {
                throw NetworkError.rollbackFailed(cause: error, rollback: rollback)
            }
            throw NetworkError.applyFailed(cause: error, rollback: report)
        }
    }

    public func primaryService() throws -> Identity? {
        try executor.withLockedSession { session in try session.primaryService() }
    }

    /// Retries recovery after a failure or restart. Settings edited externally are preserved.
    /// Entries for unavailable services remain in the journal so recovery can be retried.
    @discardableResult
    public func restore() throws -> RestoreReport {
        // Taking the SCPreferences lock can prompt even when there is nothing to restore.
        guard try recovery.load() != nil else { return RestoreReport() }
        return try restore(transactionID: nil)
    }

    private func restore(transactionID: UUID?) throws -> RestoreReport {
        try executor.withLockedSession { session in
            var report = RestoreReport()
            guard let data = try recovery.load() else { return report }
            let journal = try Self.decode(data)
            if let transactionID, journal.transactionID != transactionID { throw NetworkError.recoveryPending }
            let identities = Set(session.services.map(\.identity))
            var remaining: [Entry] = []
            var shouldActivate = false
            for entry in journal.entries {
                guard journal.locationID == session.locationID, identities.contains(entry.service) else {
                    remaining.append(entry)
                    report.unavailable += entry.changes.map { entry.target($0.setting) }
                    continue
                }
                var configuration = try session.read(entry.entity, serviceID: entry.service.serviceID) ?? [:]
                var changed = false
                for change in entry.changes {
                    let target = entry.target(change.setting)
                    let current = try? Self.values(for: target, in: configuration)
                    if current == change.original {
                        // A previous restore may have committed before activation failed.
                        shouldActivate = true
                    } else if current == change.applied {
                        Self.replace(change.setting, with: change.original, in: &configuration)
                        report.restored.append(target)
                        changed = true
                    } else {
                        report.changedExternally.append(target)
                    }
                }
                if changed {
                    let restored = configuration.isEmpty && !entry.hadEntity ? nil : configuration
                    try session.stage(restored, for: entry.entity, serviceID: entry.service.serviceID)
                }
            }
            if !report.restored.isEmpty { try session.commit() }
            if shouldActivate || !report.restored.isEmpty { try session.activate() }
            if remaining.isEmpty {
                try recovery.save(nil)
            } else if remaining.count != journal.entries.count {
                try save(Journal(version: journal.version, transactionID: journal.transactionID,
                                 locationID: journal.locationID, entries: remaining))
            }
            return report
        }
    }

    private enum Value: Codable, Equatable {
        case flag(Bool)
        case number(Int)
        case string(String)
        case list([String])

        var propertyList: Any {
            switch self {
            case .flag(let value): return value
            case .number(let value): return value
            case .string(let value): return value
            case .list(let value): return value
            }
        }
    }

    private struct Change: Codable {
        let setting: Setting
        let original: [String: Value]
        let applied: [String: Value]
    }

    private struct Entry: Codable {
        let service: Identity
        let entity: Entity
        let hadEntity: Bool
        let changes: [Change]

        func target(_ setting: Setting) -> Target { Target(service: service, setting: setting) }
    }

    private struct Journal: Codable {
        let version: Int
        let transactionID: UUID
        let locationID: String
        let entries: [Entry]
    }

    private func stageApply(_ entity: Entity, to service: Identity, proxy: Proxy?, in session: any CommandSession) throws -> Entry? {
        let captured = try session.read(entity, serviceID: service.serviceID)
        var configuration = captured ?? [:]
        var changes: [Change] = []
        for setting in Setting.allCases where setting.entity == entity {
            let original = try Self.values(for: Target(service: service, setting: setting), in: configuration)
            let applied = Self.desiredValues(for: setting, original: original, proxy: proxy)
            if original != applied {
                Self.replace(setting, with: applied, in: &configuration)
                changes.append(Change(setting: setting, original: original, applied: applied))
            }
        }
        guard !changes.isEmpty else { return nil }
        try session.stage(configuration, for: entity, serviceID: service.serviceID)
        return Entry(service: service, entity: entity, hadEntity: captured != nil, changes: changes)
    }

    private static func desiredValues(for setting: Setting, original: [String: Value], proxy: Proxy?) -> [String: Value] {
        let keys = setting.keys
        switch setting {
        case .dns:
            let servers: [String]
            if case .list(let existing) = original[keys[0]] { servers = existing } else { servers = [] }
            return servers.contains(appendedDNS) ? original : [keys[0]: .list(servers + [appendedDNS])]
        case .bypass:
            guard let proxy, !proxy.bypassDomains.isEmpty else { return original }
            var domains: [String] = []
            if case .list(let existing) = original[keys[0]] {
                domains = existing.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.contains("\0") }
            }
            var seen = Set(domains)
            domains.append(contentsOf: proxy.bypassDomains.filter { seen.insert($0).inserted })
            return [keys[0]: .list(domains)]
        case .http, .https, .socks:
            guard let proxy else { return original }
            return [keys[0]: .number(1), keys[1]: .string(proxyHost), keys[2]: .number(proxy.port)]
        }
    }

    private static func values(for target: Target, in configuration: [String: Any]) throws -> [String: Value] {
        var values: [String: Value] = [:]
        let setting = target.setting
        for key in setting.keys {
            guard let raw = configuration[key] else { continue }
            switch raw {
            case let list as [String]: values[key] = .list(list)
            case let string as String: values[key] = .string(string)
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
                values[key] = .flag(number.boolValue)
            case let number as NSNumber where number == NSNumber(value: number.intValue):
                values[key] = .number(number.intValue)
            default: throw NetworkError.invalidConfiguration(target)
            }
        }
        guard validValues(values, for: setting) else { throw NetworkError.invalidConfiguration(target) }
        return values
    }

    private static func validValues(_ values: [String: Value], for setting: Setting) -> Bool {
        let keys = setting.keys
        return values.allSatisfy { key, value in
            switch (setting, value) {
            case (.dns, .list), (.bypass, .list): return key == keys[0]
            case (.http, _), (.https, _), (.socks, _):
                switch value {
                case .flag: return key == keys[0]
                case .number: return key == keys[0] || key == keys[2]
                case .string: return key == keys[1]
                case .list: return false
                }
            default: return false
            }
        }
    }

    private static func replace(_ setting: Setting, with values: [String: Value], in configuration: inout [String: Any]) {
        for key in setting.keys { configuration[key] = values[key]?.propertyList }
    }

    private func save(_ journal: Journal) throws {
        let data = try JSONEncoder().encode(journal)
        // Never commit a change if its recovery record cannot be read back.
        _ = try Self.decode(data)
        try recovery.save(data)
    }

    private static func decode(_ data: Data) throws -> Journal {
        guard data.count <= maxJournalBytes, let journal = try? JSONDecoder().decode(Journal.self, from: data),
              journal.version == 1, !journal.entries.isEmpty, !journal.locationID.isEmpty else {
            throw NetworkError.invalidJournal
        }
        var targets = Set<Target>()
        var entities: [Identity: Set<Entity>] = [:]
        for entry in journal.entries {
            guard !entry.service.serviceID.isEmpty, !entry.changes.isEmpty,
                  entities[entry.service, default: []].insert(entry.entity).inserted else {
                throw NetworkError.invalidJournal
            }
            for change in entry.changes {
                guard change.setting.entity == entry.entity, targets.insert(entry.target(change.setting)).inserted,
                      entry.hadEntity || change.original.isEmpty, change.original != change.applied,
                      validValues(change.original, for: change.setting), validApplied(change) else {
                    throw NetworkError.invalidJournal
                }
            }
        }
        return journal
    }

    private static func validApplied(_ change: Change) -> Bool {
        let keys = change.setting.keys
        switch change.setting {
        case .dns:
            return change.applied == desiredValues(for: .dns, original: change.original, proxy: nil)
        case .bypass:
            if change.applied.isEmpty { return true }
            guard case .list(let domains) = change.applied[keys[0]], !domains.isEmpty, validDomains(domains) else {
                return false
            }
            return change.applied.count == 1
        case .http, .https, .socks:
            guard case .number(let port) = change.applied[keys[2]], validPort(port) else { return false }
            return change.applied == desiredValues(for: change.setting, original: [:], proxy: Proxy(port: port))
        }
    }

    private static func validPort(_ port: Int) -> Bool { (1...65535).contains(port) }

    private static func validDomains(_ domains: [String]) -> Bool {
        domains.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.contains("\0") }
    }
}

extension NativeSystemNetwork {
    // Keep a single authorization reference for the executor's lifetime. macOS
    // decides when its rights expire. No credentials are persisted by the app.
    final class AuthorizationSession: @unchecked Sendable {
        private let lock = NSLock()
        private var owned: AuthorizationRef?

        func reference() throws -> AuthorizationRef {
            lock.lock()
            defer { lock.unlock() }
            if let owned { return owned }
            var reference: AuthorizationRef?
            let status = AuthorizationCreate(nil, nil, [], &reference)
            guard status == errAuthorizationSuccess, let reference else {
                throw NetworkError.authorizationFailed(status)
            }
            owned = reference
            return reference
        }

        deinit { if let owned { AuthorizationFree(owned, []) } }
    }

    public struct SystemConfigurationExecutor: CommandExecutor {
        private let authorization: @Sendable () -> AuthorizationRef?
        private let owned: AuthorizationSession?

        /// Supply an existing authorization if writes require elevated privileges.
        public init(createAuthorization: Bool = false, authorization: @escaping @Sendable () -> AuthorizationRef? = { nil }) {
            self.authorization = authorization
            self.owned = createAuthorization ? AuthorizationSession() : nil
        }

        public func withLockedSession<T>(_ operation: (any CommandSession) throws -> T) throws -> T {
            let name = "CustomVPN" as CFString
            let session: SCPreferences?
            if let authorization = try authorization() ?? owned?.reference() {
                session = SCPreferencesCreateWithAuthorization(nil, name, nil, authorization)
            } else {
                session = SCPreferencesCreate(nil, name, nil)
            }
            guard let preferences = session else { throw Self.failure("create preferences session") }
            guard SCPreferencesLock(preferences, false) else { throw Self.failure("lock preferences") }
            defer { SCPreferencesUnlock(preferences) }
            return try operation(Session(preferences))
        }

        private static func failure(_ operation: String) -> NetworkError {
            .systemConfiguration(operation: operation, status: Int(SCError()))
        }

        private struct Session: CommandSession {
            let preferences: SCPreferences
            let locationID: String
            let services: [Service]

            init(_ preferences: SCPreferences) throws {
                guard let location = SCNetworkSetCopyCurrent(preferences), let id = SCNetworkSetGetSetID(location),
                      let members = SCNetworkSetCopyServices(location) as? [SCNetworkService] else {
                    throw failure("read network location and services")
                }
                self.preferences = preferences
                locationID = id as String
                services = try members.map { service in
                    guard let id = SCNetworkServiceGetServiceID(service) else { throw failure("read network service ID") }
                    let adapter = SCNetworkServiceGetInterface(service)
                        .flatMap { SCNetworkInterfaceGetBSDName($0) } as String?
                    let identity = Identity(serviceID: id as String, adapter: adapter)
                    return Service(identity: identity, isEnabled: SCNetworkServiceGetEnabled(service))
                }
            }

            func primaryService() throws -> Identity? {
                guard let store = SCDynamicStoreCreate(nil, "CustomVPN" as CFString, nil, nil) else {
                    throw failure("open dynamic store")
                }
                for family in [kSCEntNetIPv4, kSCEntNetIPv6] {
                    let key = SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, family)
                    guard let global = SCDynamicStoreCopyValue(store, key) else {
                        guard SCError() == kSCStatusNoKey else { throw failure("read primary network service") }
                        continue
                    }
                    guard let fields = global as? [String: Any] else { return nil }
                    guard let id = fields[kSCDynamicStorePropNetPrimaryService as String] as? String,
                          let adapter = fields[kSCDynamicStorePropNetPrimaryInterface as String] as? String else {
                        continue
                    }
                    return Identity(serviceID: id, adapter: adapter)
                }
                return nil
            }

            func read(_ entity: Entity, serviceID: String) throws -> [String: Any]? {
                let root = try servicePath(serviceID)
                let raw = SCPreferencesPathGetValue(preferences, root)
                guard let fields = raw as? [String: Any] else { throw failure("read network service") }
                guard let value = fields[entity.rawValue] else { return nil }
                guard let configuration = value as? [String: Any], configuration["__LINK__"] == nil else {
                    throw NetworkError.systemConfiguration(operation: "read \(entity.rawValue)", status: kSCStatusFailed)
                }
                return configuration
            }

            func stage(_ configuration: [String: Any]?, for entity: Entity, serviceID: String) throws {
                let root = try servicePath(serviceID) as String
                let path = "\(root)/\(entity.rawValue)" as CFString
                let staged: Bool
                if let configuration {
                    staged = SCPreferencesPathSetValue(preferences, path, configuration as CFDictionary)
                } else {
                    staged = SCPreferencesPathRemoveValue(preferences, path)
                }
                guard staged else { throw failure("stage \(entity.rawValue)") }
            }

            func commit() throws {
                guard SCPreferencesCommitChanges(preferences) else { throw failure("commit preferences") }
            }

            func activate() throws {
                guard SCPreferencesApplyChanges(preferences) else { throw failure("apply preferences") }
            }

            private func servicePath(_ serviceID: String) throws -> CFString {
                guard !serviceID.isEmpty, !serviceID.contains("/"), services.contains(where: { $0.identity.serviceID == serviceID }) else {
                    throw NetworkError.systemConfiguration(operation: "resolve network service", status: kSCStatusNoKey)
                }
                return "/NetworkServices/\(serviceID)" as CFString
            }
        }
    }
}
