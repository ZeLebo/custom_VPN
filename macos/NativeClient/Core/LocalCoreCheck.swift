import Foundation

public struct LocalCoreCheck: Sendable {
    public static let group = "Native dev"
    public let engine: CoreEngine
    private let directory: URL

    public static func connect(executable: URL) async throws -> Self {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cvpn-native-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let profile = directory.appendingPathComponent("test-profile.yaml")
            let bundled = CoreEngine.bundledGeoData(for: executable) != nil
            let fixture = configuration + (bundled ? "\n" + offlineDNS : "")
            try fixture.write(to: profile, atomically: true, encoding: .utf8)
            let engine = try await CoreEngine.launch(executable: executable, homeDirectory: directory)
            do {
                try await engine.configure(try await engine.profileJSON(at: profile))
                return Self(engine: engine, directory: directory)
            } catch {
                await engine.close()
                throw error
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    public func close() async {
        await engine.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private static let configuration = """
    mode: rule
    find-process-mode: off
    log-level: error
    allow-lan: false
    mixed-port: 0
    tun: { enable: false }
    proxy-groups:
      - { name: Native dev, type: select, proxies: [DIRECT, REJECT] }
    rules:
      - MATCH,Native dev
    """

    // Exercise TUN's DNS dependencies without opening a DNS socket or a tunnel.
    // Any missing database must fail the package check even on an online Mac.
    private static let offlineDNS = """
    geox-url:
      geosite: http://127.0.0.1:1/geosite
      geoip: http://127.0.0.1:1/geoip
      mmdb: http://127.0.0.1:1/mmdb
      asn: http://127.0.0.1:1/asn
    dns:
      enable: true
      listen: ""
      enhanced-mode: fake-ip
      nameserver: [127.0.0.1]
      nameserver-policy:
        "geosite:cn": 127.0.0.1
      fallback: [127.0.0.1]
      fallback-filter: { geoip: true, geoip-code: CN, geosite: [gfw] }
    """
}
