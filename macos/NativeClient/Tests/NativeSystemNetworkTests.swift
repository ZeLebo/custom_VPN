import CFNetwork
import Foundation
import XCTest
@testable import NativeCore

final class NativeSystemNetworkTests: XCTestCase {
    func testReusesAuthorizationReferenceWithinSession() throws {
        let session = NativeSystemNetwork.AuthorizationSession()
        let reference = try session.reference()
        XCTAssertEqual(try session.reference(), reference)
    }

    func testNoAuthorizationSessionForEmptyRecoveryJournal() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        try await network.restore()
        XCTAssertEqual(fake.sessions, 0)
        try await network.apply(proxy: .init(port: 7890))
        XCTAssertEqual(fake.sessions, 1)
        try await network.restore()
        try await network.restore()
        XCTAssertEqual(fake.sessions, 2)
    }

    func testProxyChangesNeverStageDNSOrUndoAManualReset() async throws {
        let fake = FakeNetwork()
        fake.failStaging = .dns
        let network = fake.makeAdapter()
        fake.set(["ServerAddresses": ["192.0.2.1"]], .dns, FakeNetwork.ethernet)
        try await network.apply(proxy: .init(port: 7890))
        XCTAssertEqual(fake.get(.dns, FakeNetwork.ethernet)?["ServerAddresses"] as? [String], ["192.0.2.1"])
        XCTAssertNil(fake.get(.dns, FakeNetwork.wifi))
        fake.set(nil, .dns, FakeNetwork.ethernet)
        let report = try await fake.makeAdapter().restore()
        XCTAssertTrue(report.changedExternally.isEmpty)
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
        XCTAssertNil(fake.get(.dns, FakeNetwork.wifi))
        XCTAssertNil(fake.journal)
    }

    func testBlankExistingExceptionsListDoesNotBreakProxyApplyOrRestore() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        fake.set(["ExceptionsList": [""], "FTPPassive": 1], .proxies, FakeNetwork.wifi)

        try await network.apply(proxy: .init(port: 7890, bypassDomains: ["localhost", "*.local"]))
        XCTAssertEqual(fake.get(.proxies, FakeNetwork.wifi)?["ExceptionsList"] as? [String], ["localhost", "*.local"])
        XCTAssertEqual(fake.get(.proxies, FakeNetwork.wifi)?["HTTPEnable"] as? Int, 1)

        let report = try await network.restore()
        XCTAssertTrue(report.changedExternally.isEmpty)
        XCTAssertEqual(fake.get(.proxies, FakeNetwork.wifi)?["ExceptionsList"] as? [String], [""])
        XCTAssertNil(fake.journal)
    }

    func testWireGuardSplitDNSAndSubnetsBypassProxyOnlyWhileConnected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "nameserver 10.44.2.1\ntimeout 2\n".write(to: directory.appendingPathComponent("office.test"), atomically: true, encoding: .utf8)
        try "nameserver 10.45.0.1\n".write(to: directory.appendingPathComponent("other.test"), atomically: true, encoding: .utf8)
        let key = "State:/Network/Service/wg/IPv4"
        var services: [String: [String: Any]] = [
            "Setup:/Network/Service/wg/Interface": ["SubType": "com.wireguard.macos"],
            "Setup:/Network/Service/other/Interface": ["SubType": "other.vpn"],
            "State:/Network/Service/other/IPv4": ["InterfaceName": "utun3", "AdditionalRoutes": [
                ["DestinationAddress": "10.45.0.0", "SubnetMask": "255.255.0.0"]
            ]]
        ]
        XCTAssertEqual(WireGuardBypass.exceptions(services, resolverDirectory: directory), WireGuardBypass.local)
        services[key] = ["InterfaceName": "utun8", "Addresses": ["10.44.2.9"], "AdditionalRoutes": [
            ["DestinationAddress": "10.44.2.9", "SubnetMask": "255.255.255.255"],
            ["DestinationAddress": "10.44.0.0", "SubnetMask": "255.255.0.0"],
            ["DestinationAddress": "192.168.7.0", "SubnetMask": "255.255.255.0"],
            ["DestinationAddress": "192.0.2.5", "SubnetMask": "255.255.255.255"],
            ["DestinationAddress": "0.0.0.0", "SubnetMask": "0.0.0.0"],
            ["DestinationAddress": "10.0.0.0", "SubnetMask": "255.0.255.0"]
        ]]
        let bypass = WireGuardBypass.exceptions(services, resolverDirectory: directory)
        XCTAssertEqual(bypass, WireGuardBypass.local + ["*.office.test", "10.44.0.0/16", "192.0.2.5", "192.168.7.0/24", "office.test"])
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        try await network.apply(proxy: .init(port: 7890, bypassDomains: bypass))
        let settings = try XCTUnwrap(fake.get(.proxies, FakeNetwork.wifi))
        func isDirect(_ host: String) -> Bool {
            let url = URL(string: "https://\(host)/")!
            let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings as CFDictionary).takeRetainedValue() as? [[String: Any]]
            return proxies?.first?[kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String
        }
        for host in ["office.test", "app.office.test", "10.44.30.10", "192.168.7.63", "192.0.2.5"] {
            XCTAssertTrue(isDirect(host), host)
        }
        for host in ["other.test", "notoffice.test", "10.45.0.1", "192.168.70.63", "192.0.2.6"] {
            XCTAssertFalse(isDirect(host), host)
        }
        try await network.restore()
        XCTAssertNil(fake.get(.proxies, FakeNetwork.wifi))
        let dnsKey = "State:/Network/Service/wg/DNS"
        services[dnsKey] = ["ServerAddresses": ["10.44.2.1"], "SupplementalMatchDomains": ["Dept.Test.", "", ".", "*"]]
        let split = WireGuardBypass.exceptions(services, resolverDirectory: directory)
        XCTAssertEqual(Set(split).subtracting(bypass), ["dept.test", "*.dept.test"])
        services[dnsKey]?["ServerAddresses"] = ["192.0.2.8"]
        XCTAssertEqual(WireGuardBypass.exceptions(services, resolverDirectory: directory), bypass)
        services[key] = nil
        XCTAssertEqual(WireGuardBypass.exceptions(services, resolverDirectory: directory), WireGuardBypass.local)
    }

    func testKeepsPreviouslyCapturedPhysicalServiceWhenPrimaryChanges() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        let originalPrimary = try await network.primaryService()
        fake.primary = FakeNetwork.wifi
        try await network.apply(appendDNS: true, dnsService: try XCTUnwrap(originalPrimary))
        XCTAssertEqual(fake.get(.dns, FakeNetwork.ethernet)?["ServerAddresses"] as? [String], ["1.1.1.1"])
        XCTAssertNil(fake.get(.dns, FakeNetwork.wifi))
        try await network.restore()
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
    }

    func testAppliesDNSOnlyToPrimaryServiceAndRestoresOriginalSettings() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        fake.set(["ServerAddresses": ["192.0.2.1", "2001:db8::1"], "SearchDomains": ["office.test"]],
                 .dns, FakeNetwork.ethernet)
        fake.set(["ServerAddresses": ["192.0.2.7"]], .dns, FakeNetwork.otherOnEthernet)
        fake.set(["HTTPEnable": 0, "HTTPProxy": "old.test", "HTTPPort": 3128,
                  "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "https://pac.test/proxy.pac",
                  "ProxyAutoDiscoveryEnable": 1, "FTPEnable": 1, "FTPProxy": "ftp.test",
                  "ExcludeSimpleHostnames": 1, "ExceptionsList": ["*.old.test"]], .proxies, FakeNetwork.ethernet)

        try await network.apply(appendDNS: true, proxy: .init(port: 7890, bypassDomains: ["*.local"]))

        let dns = fake.get(.dns, FakeNetwork.ethernet)
        XCTAssertEqual(dns?["ServerAddresses"] as? [String], ["192.0.2.1", "2001:db8::1", "1.1.1.1"])
        XCTAssertEqual(dns?["SearchDomains"] as? [String], ["office.test"])
        XCTAssertEqual(fake.get(.dns, FakeNetwork.otherOnEthernet)?["ServerAddresses"] as? [String], ["192.0.2.7"])
        XCTAssertNil(fake.get(.dns, FakeNetwork.wifi))
        XCTAssertNil(fake.get(.proxies, FakeNetwork.disabled))
        for id in [FakeNetwork.ethernet, FakeNetwork.otherOnEthernet, FakeNetwork.wifi] {
            let proxy = try XCTUnwrap(fake.get(.proxies, id))
            for kind in ["HTTP", "HTTPS", "SOCKS"] {
                XCTAssertEqual(proxy["\(kind)Enable"] as? Int, 1)
                XCTAssertEqual(proxy["\(kind)Proxy"] as? String, "127.0.0.1")
                XCTAssertEqual(proxy["\(kind)Port"] as? Int, 7890)
            }
            XCTAssertEqual(proxy["ExceptionsList"] as? [String], id == FakeNetwork.ethernet ? ["*.old.test", "*.local"] : ["*.local"])
        }
        XCTAssertEqual(fake.events, ["journal", "commit", "activate"])
        let applied = fake.get(.proxies, FakeNetwork.ethernet)
        XCTAssertEqual(applied?["ProxyAutoConfigEnable"] as? Int, 1)
        XCTAssertEqual(applied?["ProxyAutoConfigURLString"] as? String, "https://pac.test/proxy.pac")
        XCTAssertEqual(applied?["ProxyAutoDiscoveryEnable"] as? Int, 1)
        XCTAssertEqual(applied?["FTPEnable"] as? Int, 1)
        XCTAssertEqual(applied?["ExcludeSimpleHostnames"] as? Int, 1)

        fake.primary = FakeNetwork.wifi
        let report = try await network.restore()
        XCTAssertEqual(report.restored.count, 13)
        XCTAssertTrue(report.changedExternally.isEmpty)
        XCTAssertTrue(report.unavailable.isEmpty)
        XCTAssertEqual(fake.get(.dns, FakeNetwork.ethernet)?["ServerAddresses"] as? [String], ["192.0.2.1", "2001:db8::1"])
        XCTAssertEqual(fake.get(.dns, FakeNetwork.ethernet)?["SearchDomains"] as? [String], ["office.test"])
        let restored = fake.get(.proxies, FakeNetwork.ethernet)
        XCTAssertEqual(restored?["HTTPEnable"] as? Int, 0)
        XCTAssertEqual(restored?["HTTPProxy"] as? String, "old.test")
        XCTAssertEqual(restored?["HTTPPort"] as? Int, 3128)
        XCTAssertNil(restored?["HTTPSProxy"])
        XCTAssertNil(restored?["SOCKSProxy"])
        XCTAssertEqual(restored?["ExceptionsList"] as? [String], ["*.old.test"])
        XCTAssertEqual(restored?["FTPProxy"] as? String, "ftp.test")
        XCTAssertNil(fake.get(.proxies, FakeNetwork.wifi))
        XCTAssertNil(fake.journal)
    }

    func testRestartRestoresOwnedSettingsAndPreservesConcurrentEdits() async throws {
        let fake = FakeNetwork()
        fake.set(["ExceptionsList": ["*.old.test"]], .proxies, FakeNetwork.ethernet)
        try await fake.makeAdapter().apply(appendDNS: true, proxy: .init(port: 7890))
        XCTAssertEqual(fake.get(.proxies, FakeNetwork.ethernet)?["ExceptionsList"] as? [String], ["*.old.test"])
        fake.set(["ServerAddresses": ["1.1.1.1", "9.9.9.9"]], .dns, FakeNetwork.ethernet)
        var edited = try XCTUnwrap(fake.get(.proxies, FakeNetwork.ethernet))
        edited["HTTPProxy"] = "user.test"
        edited["ProxyAutoConfigEnable"] = 1
        fake.set(edited, .proxies, FakeNetwork.ethernet)

        let restarted = fake.makeAdapter()
        let report = try await restarted.restore()

        XCTAssertEqual(report.changedExternally.map(\.setting), [.dns, .http])
        XCTAssertEqual(fake.get(.dns, FakeNetwork.ethernet)?["ServerAddresses"] as? [String], ["1.1.1.1", "9.9.9.9"])
        let restored = fake.get(.proxies, FakeNetwork.ethernet)
        XCTAssertEqual(restored?["HTTPProxy"] as? String, "user.test")
        XCTAssertEqual(restored?["HTTPPort"] as? Int, 7890)
        XCTAssertEqual(restored?["ProxyAutoConfigEnable"] as? Int, 1)
        XCTAssertNil(restored?["HTTPSProxy"])
        XCTAssertEqual(restored?["ExceptionsList"] as? [String], ["*.old.test"])
        XCTAssertNil(fake.journal)
        let repeated = try await restarted.restore()
        XCTAssertTrue(repeated.restored.isEmpty)
    }

    func testMissingAdapterDoesNotLeaveProxyOnOtherServices() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        let original = fake.services
        try await network.apply(proxy: .init(port: 7890, bypassDomains: ["*.local"]))
        fake.services.removeAll { $0.identity == FakeNetwork.ethernet }
        let partial = try await network.restore()
        XCTAssertEqual(Set(partial.unavailable.map(\.service)), [FakeNetwork.ethernet])
        XCTAssertNil(fake.get(.proxies, FakeNetwork.wifi))
        XCTAssertNil(fake.get(.proxies, FakeNetwork.otherOnEthernet))
        XCTAssertNotNil(fake.journal)
        fake.services = original
        let retried = try await fake.makeAdapter().restore()
        XCTAssertTrue(retried.unavailable.isEmpty)
        XCTAssertNil(fake.get(.proxies, FakeNetwork.ethernet))
        XCTAssertNil(fake.journal)
    }

    func testRecoveryBindsLocationServiceAndAdapter() async throws {
        let fake = FakeNetwork()
        try await fake.makeAdapter().apply(appendDNS: true)
        let restarted = fake.makeAdapter()
        fake.location = "Away"
        var report = try await restarted.restore()
        XCTAssertEqual(report.unavailable.map(\.service), [FakeNetwork.ethernet])
        XCTAssertEqual(fake.events, ["journal", "commit", "activate"])

        fake.location = "Home"
        let movedService = NativeSystemNetwork.Identity(serviceID: FakeNetwork.ethernet.serviceID, adapter: "en9")
        fake.services = [.init(identity: movedService, isEnabled: true), .init(identity: FakeNetwork.otherOnEthernet, isEnabled: true)]
        report = try await restarted.restore()
        XCTAssertEqual(report.unavailable.map(\.service), [FakeNetwork.ethernet])
        XCTAssertEqual(fake.get(.dns, movedService)?["ServerAddresses"] as? [String], ["1.1.1.1"])
        XCTAssertNotNil(fake.journal)

        fake.services = [.init(identity: FakeNetwork.ethernet, isEnabled: false)]
        report = try await restarted.restore()
        XCTAssertEqual(report.restored.map(\.service), [FakeNetwork.ethernet])
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
        XCTAssertNil(fake.journal)
    }

    func testExistingCloudflareDNSAndMismatchedPrimary() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        fake.set(["ServerAddresses": ["1.1.1.1", "8.8.8.8"]], .dns, FakeNetwork.ethernet)
        try await network.apply(appendDNS: true)
        XCTAssertTrue(fake.events.isEmpty)
        XCTAssertNil(fake.journal)

        fake.primary = .init(serviceID: FakeNetwork.ethernet.serviceID, adapter: "en10")
        do {
            try await network.apply(appendDNS: true, proxy: .init(port: 7890))
            XCTFail("Expected a primary service mismatch")
        } catch NativeSystemNetwork.NetworkError.noPrimaryService {}
        XCTAssertTrue(fake.events.isEmpty)
    }

    func testStageAndJournalFailuresDoNotCommit() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        fake.failStaging = .proxies
        do {
            try await network.apply(appendDNS: true, proxy: .init(port: 7890))
            XCTFail("Expected staging failure")
        } catch FakeNetwork.Failure.stage {}
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
        XCTAssertNil(fake.journal)
        XCTAssertTrue(fake.events.isEmpty)

        fake.failStaging = nil
        fake.failSaving = true
        do {
            try await network.apply(appendDNS: true)
            XCTFail("Expected journal failure")
        } catch FakeNetwork.Failure.save {}
        XCTAssertTrue(fake.events.isEmpty)
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
    }

    func testActivationFailureRollsBackCommittedDNSAndProxy() async throws {
        let fake = FakeNetwork()
        fake.set(["ServerAddresses": ["9.9.9.9"]], .dns, FakeNetwork.ethernet)
        fake.failActivations = 1
        do {
            try await fake.makeAdapter().apply(appendDNS: true, proxy: .init(port: 7890))
            XCTFail("Expected activation failure")
        } catch NativeSystemNetwork.NetworkError.applyFailed(let cause, let report) {
            XCTAssertEqual(cause as? FakeNetwork.Failure, .activate)
            XCTAssertEqual(report.restored.count, 10)
        }
        XCTAssertEqual(fake.events, ["journal", "commit", "activate", "commit", "activate", "clear"])
        XCTAssertEqual(fake.get(.dns, FakeNetwork.ethernet)?["ServerAddresses"] as? [String], ["9.9.9.9"])
        XCTAssertNil(fake.get(.proxies, FakeNetwork.ethernet))
        XCTAssertNil(fake.journal)
    }

    func testCommitErrorAfterWriteStillRollsBack() async throws {
        let fake = FakeNetwork()
        fake.failAfterCommit = true
        do {
            try await fake.makeAdapter().apply(appendDNS: true)
            XCTFail("Expected commit failure")
        } catch NativeSystemNetwork.NetworkError.applyFailed(let cause, let report) {
            XCTAssertEqual(cause as? FakeNetwork.Failure, .commit)
            XCTAssertEqual(report.restored.map(\.setting), [.dns])
        }
        XCTAssertEqual(fake.events, ["journal", "commit", "commit", "activate", "clear"])
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
        XCTAssertNil(fake.journal)
    }

    func testRestartRetriesActivationAfterRollbackCommitted() async throws {
        let fake = FakeNetwork()
        fake.failActivations = 2
        do {
            try await fake.makeAdapter().apply(appendDNS: true)
            XCTFail("Expected apply and rollback activation failures")
        } catch NativeSystemNetwork.NetworkError.rollbackFailed(let cause, let rollback) {
            XCTAssertEqual(cause as? FakeNetwork.Failure, .activate)
            XCTAssertEqual(rollback as? FakeNetwork.Failure, .activate)
        }
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
        XCTAssertNotNil(fake.journal)

        let report = try await fake.makeAdapter().restore()
        XCTAssertTrue(report.restored.isEmpty)
        XCTAssertNil(fake.journal)
        XCTAssertEqual(fake.events, ["journal", "commit", "activate", "commit", "activate", "activate", "clear"])
    }

    func testRejectsOversizeOrCorruptJournalBeforeMutating() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        for data in [Data(repeating: 0, count: 300 * 1024), Data(#"{"version":2,"entries":[]}"#.utf8)] {
            fake.journal = data
            do {
                try await network.restore()
                XCTFail("Expected invalid journal")
            } catch NativeSystemNetwork.NetworkError.invalidJournal {}
            XCTAssertTrue(fake.events.isEmpty)
            XCTAssertEqual(fake.journal, data)
        }
    }

    func testConcurrentApplyCannotReplaceOriginalSnapshot() async throws {
        let fake = FakeNetwork()
        let network = fake.makeAdapter()
        let attempts = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for port in [7890, 7891] {
                group.addTask {
                    do {
                        try await network.apply(appendDNS: true, proxy: .init(port: port))
                        return true
                    } catch NativeSystemNetwork.NetworkError.recoveryPending {
                        return false
                    } catch {
                        XCTFail("Unexpected apply error: \(error)")
                        return false
                    }
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(attempts.filter { $0 }.count, 1)
        XCTAssertEqual(fake.events, ["journal", "commit", "activate"])
        try await network.restore()
        XCTAssertNil(fake.get(.dns, FakeNetwork.ethernet))
        XCTAssertNil(fake.get(.proxies, FakeNetwork.ethernet))
    }
}

private final class FakeNetwork: NativeSystemNetwork.CommandExecutor, @unchecked Sendable {
    typealias Network = NativeSystemNetwork
    typealias Identity = Network.Identity
    typealias Entity = Network.Entity

    enum Failure: Error { case stage, save, commit, activate }

    static let wifi = Identity(serviceID: "Wi-Fi service", adapter: "en0")
    static let ethernet = Identity(serviceID: "USB 10/100/1000 LAN", adapter: "en1")
    static let otherOnEthernet = Identity(serviceID: "Second Ethernet service", adapter: "en1")
    static let disabled = Identity(serviceID: "Disabled service", adapter: "en3")

    private let lock = NSRecursiveLock()
    private var configurations: [String: [Entity: [String: Any]]] = [:]
    var location = "Home"
    var services = [wifi, ethernet, otherOnEthernet, disabled].map { Network.Service(identity: $0, isEnabled: $0 != disabled) }
    var primary: Identity? = ethernet
    var journal: Data?
    var events: [String] = []
    var sessions = 0
    var failStaging: Entity?
    var failSaving = false
    var failAfterCommit = false
    var failActivations = 0

    func makeAdapter() -> Network {
        Network(executor: self, recovery: .init(load: { self.journal }, save: { data in
            guard !self.failSaving else { throw Failure.save }
            self.events.append(data == nil ? "clear" : "journal")
            self.journal = data
        }))
    }

    func get(_ entity: Entity, _ service: Identity) -> [String: Any]? {
        configurations[service.serviceID]?[entity]
    }

    func set(_ configuration: [String: Any]?, _ entity: Entity, _ service: Identity) {
        configurations[service.serviceID, default: [:]][entity] = configuration
    }

    func withLockedSession<T>(_ operation: (any Network.CommandSession) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        sessions += 1
        return try operation(Session(network: self))
    }

    private final class Session: Network.CommandSession {
        let network: FakeNetwork
        var staged: [String: [Entity: [String: Any]]]

        var locationID: String { network.location }
        var services: [Network.Service] { network.services }

        init(network: FakeNetwork) {
            self.network = network
            staged = network.configurations
        }

        func primaryService() throws -> Identity? { network.primary }

        func read(_ entity: Entity, serviceID: String) throws -> [String: Any]? { staged[serviceID]?[entity] }

        func stage(_ configuration: [String: Any]?, for entity: Entity, serviceID: String) throws {
            if network.failStaging == entity { throw Failure.stage }
            staged[serviceID, default: [:]][entity] = configuration
        }

        func commit() throws {
            network.events.append("commit")
            network.configurations = staged
            if network.failAfterCommit {
                network.failAfterCommit = false
                throw Failure.commit
            }
        }

        func activate() throws {
            network.events.append("activate")
            if network.failActivations > 0 {
                network.failActivations -= 1
                throw Failure.activate
            }
        }
    }
}
