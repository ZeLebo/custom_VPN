import Darwin
import Foundation
import XCTest
@testable import NativeCore

final class NativeLocalRuntimeTests: XCTestCase {
    func testStopDuringInPlaceConfigureDoesNotFallThroughToFullReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RuntimeStopTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let launchesFile = root.appendingPathComponent("launches.log")
        let listenersFile = root.appendingPathComponent("listeners.log")
        let inPlaceStarted = root.appendingPathComponent("inplace-started.marker")
        let releaseInPlace = root.appendingPathComponent("inplace-release.marker")
        let executable = root.appendingPathComponent("fake-runtime-core")
        let script = """
        #!/usr/bin/env python3
        import json, os, socket, sys, time

        with open("\(launchesFile.path)", "a") as f:
            f.write(f"{os.getpid()}\\n")

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])

        buf = b""
        while True:
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            req = json.loads(line.decode("utf-8"))
            method = req["method"]
            if method == "initClash":
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            elif method == "setupConfig":
                payload = json.loads(req["data"])
                cfg = payload["config"]
                if cfg.get("mixed-port", 0) != 0 and cfg.get("test-tag") == "slow-in-place":
                    open("\(inPlaceStarted.path)", "w").close()
                    deadline = time.monotonic() + 3.0
                    while not os.path.exists("\(releaseInPlace.path)") and time.monotonic() < deadline:
                        time.sleep(0.01)
                    # Return an error to ensure replace() does not fall through to full replacement after stop().
                    reply = {"id": req["id"], "method": method, "data": "in-place failed", "code": 0}
                else:
                    reply = {"id": req["id"], "method": method, "data": "", "code": 0}
            elif method == "startListener":
                with open("\(listenersFile.path)", "a") as f:
                    f.write("start\\n")
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            elif method in ("stopListener", "closeConnections", "resetConnections"):
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            else:
                reply = {"id": req["id"], "method": method, "data": "", "code": 0}
            sock.sendall((json.dumps(reply) + "\\n").encode("utf-8"))
        """
        try Data(script.utf8).write(to: executable)
        XCTAssertEqual(Darwin.chmod(executable.path, mode_t(0o700)), 0)

        let runtime = NativeLocalRuntime(
            executable: executable,
            directory: root.appendingPathComponent("runs", isDirectory: true),
            tunnelRoutesProvider: { _ in [] },
            verifyPortProvider: { _ in true },
            useVerifiedTunnelCore: false,
            tunnelPollIntervalNs: 10_000_000
        )

        let first = Data(#"{"mode":"rule","rule":["MATCH,REJECT"]}"#.utf8)
        let second = Data(#"{"mode":"rule","test-tag":"slow-in-place","rule":["MATCH,REJECT"]}"#.utf8)
        _ = try await runtime.replace(configuration: first)

        let replaceTask = Task {
            try await runtime.replace(configuration: second)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3.0
        while !FileManager.default.fileExists(atPath: inPlaceStarted.path) {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                XCTFail("Timed out waiting for in-place configure to start")
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let stopTask = Task { await runtime.stop() }
        try await Task.sleep(nanoseconds: 40_000_000)
        FileManager.default.createFile(atPath: releaseInPlace.path, contents: Data())
        await stopTask.value
        do {
            _ = try await replaceTask.value
            XCTFail("Expected replace to abort after stop()")
        } catch {}

        let launchLines = ((try? String(contentsOf: launchesFile, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline)
        let listenerLines = ((try? String(contentsOf: listenersFile, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline)
        // Only initial core (1) + scratch validator (2); never a 3rd core for full replacement.
        XCTAssertEqual(launchLines.count, 2)
        // Only the initial startListener; never started after stop().
        XCTAssertEqual(listenerLines.count, 1)
        let active = await runtime.activePort()
        XCTAssertNil(active)
        await runtime.shutdown()
    }

    func testTunnelRollbackWaitsForPreviousUtunToReappear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RuntimeRollbackTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let eventsFile = root.appendingPathComponent("events.log")
        let executable = root.appendingPathComponent("fake-tun-core")
        let script = """
        #!/usr/bin/env python3
        import json, socket, sys

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])

        buf = b""
        while True:
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            req = json.loads(line.decode("utf-8"))
            method = req["method"]
            if method == "initClash":
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            elif method == "setupConfig":
                payload = json.loads(req["data"])
                cfg = payload["config"]
                # Force in-place configure to fail while port-0 validation & replacement configure succeed.
                if cfg.get("mixed-port", 0) != 0 and cfg.get("test-tag") == "force-replace":
                    reply = {"id": req["id"], "method": method, "data": "in-place rejected", "code": 0}
                else:
                    reply = {"id": req["id"], "method": method, "data": "", "code": 0}
            elif method == "startListener":
                with open("\(eventsFile.path)", "a") as f:
                    f.write("start\\n")
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            elif method == "stopListener":
                with open("\(eventsFile.path)", "a") as f:
                    f.write("stop\\n")
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            elif method in ("closeConnections", "resetConnections"):
                reply = {"id": req["id"], "method": method, "data": True, "code": 0}
            else:
                reply = {"id": req["id"], "method": method, "data": "", "code": 0}
            sock.sendall((json.dumps(reply) + "\\n").encode("utf-8"))
        """
        try Data(script.utf8).write(to: executable)
        XCTAssertEqual(Darwin.chmod(executable.path, mode_t(0o700)), 0)

        let state = TunnelRollbackState(eventsFile: eventsFile)
        let runtime = NativeLocalRuntime(
            executable: executable,
            directory: root.appendingPathComponent("runs", isDirectory: true),
            tunnelRoutesProvider: { _ in state.routes() },
            verifyPortProvider: { _ in state.verifyPort() },
            interfaceExistsProvider: { $0 == "utun9" },
            useVerifiedTunnelCore: false,
            tunnelPollIntervalNs: 10_000_000
        )

        let first = Data(#"{"mode":"rule","rule":["MATCH,REJECT"]}"#.utf8)
        let second = Data(#"{"mode":"rule","test-tag":"force-replace","rule":["MATCH,REJECT"]}"#.utf8)
        let port = try await runtime.replace(configuration: first, useTunnel: true)
        let initialIface = await runtime.activeTunnelInterface
        XCTAssertEqual(initialIface, "utun9")

        do {
            _ = try await runtime.replace(configuration: second, useTunnel: true)
            XCTFail("Expected replacement candidate listener verification to fail")
        } catch {}

        XCTAssertEqual(state.recordedDelayPolls, 3)
        let restoredIface = await runtime.activeTunnelInterface
        XCTAssertEqual(restoredIface, "utun9")
        let healthyPort = await runtime.activePort(checkTunnelRoutes: true)
        XCTAssertEqual(healthyPort, port)
        await runtime.shutdown()
    }

    func testReconfigurationKeepsProxyPortAndDoesNotReactivateSystemProxy() async throws {
        guard let path = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: path), directory: directory)
        let first = Data(#"{"mode":"rule","rule":["MATCH,REJECT"]}"#.utf8)
        let second = Data(#"{"mode":"rule","proxy-groups":[{"name":"new","type":"select","proxies":["REJECT"]}],"rule":["MATCH,new"]}"#.utf8)
        do {
            let port = try await runtime.replace(configuration: first)
            for profile in [second, first, second] {
                let updated = try await runtime.replace(configuration: profile) { _, _ in
                    XCTFail("The system proxy must not be changed for the same endpoint")
                }
                XCTAssertEqual(updated, port)
                let active = await runtime.activePort()
                XCTAssertEqual(active, port)
                let groups = try await runtime.proxies()
                XCTAssertEqual(groups["new"] != nil, profile == second)
            }
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

    func testUsesImportedProviderCacheOfflineAndRetainsItAcrossStarts() async throws {
        guard let executablePath = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("imported-providers")
        let key = "main/proxies/00000000000000000000000000000000"
        let cached = cache.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("proxies:\n  - {name: cached, type: http, server: 127.0.0.1, port: 1}\n".utf8).write(to: cached)
        let config = Data("""
        {"mode":"rule","log-level":"silent","find-process-mode":"off",
         "proxy-providers":{"cached":{"type":"http","url":"http://127.0.0.1:1/provider.yaml","path":"profiles/providers/\(key)","interval":86400}},
         "proxy-groups":[{"name":"VPN","type":"select","use":["cached"]}],"rule":["MATCH,VPN"]}
        """.utf8)
        let executable = URL(fileURLWithPath: executablePath)
        let runs = directory.appendingPathComponent("runs")
        let first = NativeLocalRuntime(executable: executable, directory: runs)
        do {
            _ = try await first.replace(configuration: config, importedProviderCache: cache)
            let proxies = try await first.proxies()
            XCTAssertEqual(proxies["VPN"]?.now, "cached")
        } catch {
            await first.shutdown()
            throw error
        }
        await first.shutdown()
        let second = NativeLocalRuntime(executable: executable, directory: runs)
        do {
            _ = try await second.replace(configuration: config)
            let proxies = try await second.proxies()
            XCTAssertEqual(proxies["VPN"]?.now, "cached")
        } catch {
            await second.shutdown()
            throw error
        }
        await second.shutdown()
    }

    func testInvalidCandidateDoesNotReplaceConfirmedLoopbackListener() async throws {
        guard let executablePath = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: executablePath), directory: directory)
        let profile = Data(#"{"mode":"rule","log-level":"silent","find-process-mode":"off","rule":["MATCH,DIRECT"]}"#.utf8)
        do {
            let first = try await runtime.replace(configuration: profile)
            let online = await runtime.activePort()
            XCTAssertEqual(online, first)

            let invalid = Data(#"{"mode":"not-a-mode","rule":["MATCH,Missing"]}"#.utf8)
            do {
                _ = try await runtime.replace(configuration: invalid)
                XCTFail("Rejected configuration must not start a replacement proxy")
            } catch {
                let unchanged = await runtime.activePort()
                XCTAssertEqual(unchanged, first)
            }
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
        let offline = await runtime.activePort()
        XCTAssertNil(offline)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testNativeBestRoutesVideoThroughReserveWhenMainProxyFails() async throws {
        guard let executablePath = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = Pipe()
        let servers = Process()
        servers.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        servers.arguments = ["-u", "-c", Self.proxyFixture]
        servers.standardOutput = output
        servers.standardError = FileHandle.nullDevice
        try servers.run()
        defer {
            if servers.isRunning { servers.terminate() }
            servers.waitUntilExit()
        }
        let rawPorts = try JSONDecoder().decode([Int].self, from: output.fileHandleForReading.availableData)
        let store = NativeProfileStore(directory: directory)
        let main = directory.appendingPathComponent("main.yaml")
        let reserve = directory.appendingPathComponent("reserve.yaml")
        try Self.profile(port: rawPorts[0]).write(to: main, atomically: true, encoding: .utf8)
        try Self.profile(port: rawPorts[1]).write(to: reserve, atomically: true, encoding: .utf8)
        _ = try store.importYAML(from: main, label: "MAIN")
        let reserveID = try store.importYAML(from: reserve, label: "RESERV")
        try store.setReserve(profileId: reserveID, enabled: true)
        let state = try store.load()
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: executablePath), directory: directory.appendingPathComponent("runs"))
        do {
            let inputs = try await runtime.readProfiles(at: [main, reserve])
            let plan = try NativeProfilePlanner.prepare(
                main: inputs[0], reserve: inputs[1], state: state, home: directory,
                manualRoutes: ["YouTube": "vpn", "Discord": "vpn"]
            )
            var config = try XCTUnwrap(try JSONSerialization.jsonObject(with: plan.configuration) as? [String: Any])
            var groups = try XCTUnwrap(config["proxy-groups"] as? [[String: Any]])
            for index in groups.indices {
                switch groups[index]["name"] as? String {
                case "BEST VPN / YouTube": groups[index]["url"] = "http://health.example.test/health/youtube"
                case "BEST VPN / Discord": groups[index]["url"] = "http://health.example.test/health/discord"
                case "BEST VPN": groups[index]["url"] = "http://health.example.test/health/generic"
                default: break
                }
            }
            config["proxy-groups"] = groups
            let port = try await runtime.replace(configuration: JSONSerialization.data(withJSONObject: config), selected: plan.selections)
            let proxies = try await runtime.proxies()
            XCTAssertEqual(proxies["BEST VPN / YouTube"]?.now, "VPN (RESERV)")
            XCTAssertEqual(proxies["BEST VPN / Discord"]?.now, "VPN (MAIN)")
            let youtubeDelay = try await runtime.delay(proxy: "BEST VPN / YouTube", url: "http://health.example.test/health/youtube")
            XCTAssertNotNil(youtubeDelay)
            XCTAssertEqual(try Self.fetch("http://youtube.com/watch", via: port), "RESERV")
            XCTAssertEqual(try Self.fetch("http://video.googlevideo.com/stream", via: port), "RESERV")
            XCTAssertEqual(try Self.fetch("http://discord.com/gateway", via: port), "MAIN")
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

    func testTUNHostDetectionPreservesCustomConfigurationAndOtherModes() throws {
        func scoped(_ config: String, tunnel: Bool = true) throws -> [String: Any] {
            let data = try NativeLocalRuntime.isolatedConfiguration(Data(config.utf8), port: 7890, tunnel: tunnel)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func sniffer(_ config: String, tunnel: Bool = true) throws -> [String: Any]? {
            try scoped(config, tunnel: tunnel)["sniffer"] as? [String: Any]
        }
        XCTAssertNil(try sniffer(#"{"mode":"direct"}"#))
        XCTAssertNil(try sniffer(#"{"mode":"rule"}"#, tunnel: false))
        for mode in ["rule", "global"] {
            let auto = try XCTUnwrap(try sniffer(#"{"mode":"\#(mode)"}"#))
            XCTAssertEqual(auto["enable"] as? Bool, true)
            XCTAssertEqual(auto["parse-pure-ip"] as? Bool, true)
            XCTAssertEqual(auto["override-destination"] as? Bool, true)
            XCTAssertEqual(auto["force-dns-mapping"] as? Bool, true)
            let sniff = auto["sniff"] as? [String: [String: [String]]]
            XCTAssertEqual(sniff?["TLS"]?["ports"], ["443", "8443", "5228"])
            XCTAssertEqual(sniff?["QUIC"]?["ports"], ["443", "8443"])
            XCTAssertEqual(sniff?["HTTP"]?["ports"], ["80", "8080-8880"])
        }
        let withDNS = try scoped(#"{"mode":"rule","dns":{"enable":true,"nameserver":["1.1.1.1"]}}"#)
        let dns = try XCTUnwrap(withDNS["dns"] as? [String: Any])
        XCTAssertEqual(dns["direct-nameserver"] as? [String], ["system://"])

        let custom = try sniffer(#"{"sniffer":{"enable":true,"parse-pure-ip":false,"sniff":{"HTTP":{"ports":["8888"]}}}}"#)
        XCTAssertEqual(custom?["parse-pure-ip"] as? Bool, false)
        let ports = custom?["sniff"] as? [String: [String: [String]]]
        XCTAssertEqual(ports, ["HTTP": ["ports": ["8888"]]])
    }

    func testTUNMatchesDomainRulesForLocallyResolvedHTTPAndTLS() async throws {
        guard let path = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: path), directory: directory)
        let upstream = try LoopbackProxy.freePort()
        let config = Data("""
        {"mode":"rule","log-level":"silent","sniffer":{"enable":false,"sniff":{}},
         "proxies":[{"name":"vpn","type":"http","server":"127.0.0.1","port":\(upstream)}],
         "rule":["DOMAIN,guard.test,vpn","MATCH,REJECT"]}
        """.utf8)
        // Feed TUN's IP-only destination through a local SOCKS socket without opening a real TUN.
        let scoped = try NativeLocalRuntime.isolatedConfiguration(config, port: 0, tunnel: true)
        do {
            let port = try await runtime.replace(configuration: scoped)
            try await Self.runProbe(Self.domainProbe, arguments: [String(port), String(upstream)])
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

    private static let domainProbe = #"""
    import socket, ssl, struct, sys
    with socket.socket() as vpn:
        vpn.bind(('127.0.0.1', int(sys.argv[2])))
        vpn.listen()
        vpn.settimeout(2)
        for port in (80, 443, 8443):
            with socket.create_connection(('127.0.0.1', int(sys.argv[1])), timeout=3) as sock:
                sock.sendall(b'\x05\x01\x00')
                assert sock.recv(2) == b'\x05\x00'
                sock.sendall(b'\x05\x01\x00\x01' + socket.inet_aton('192.0.2.1') + struct.pack('!H', port))
                assert sock.recv(128)[:2] == b'\x05\x00'
                if port == 80:
                    sock.sendall(b'GET / HTTP/1.1\r\nHost: guard.test\r\n\r\n')
                else:
                    out = ssl.MemoryBIO()
                    tls = ssl.create_default_context().wrap_bio(ssl.MemoryBIO(), out, server_hostname='guard.test')
                    try: tls.do_handshake()
                    except ssl.SSLWantReadError: pass
                    sock.sendall(out.read())
                with vpn.accept()[0] as upstream:
                    upstream.settimeout(2)
                    line = upstream.recv(512)
                    assert line.startswith(('CONNECT guard.test:%d ' % port).encode()), line
    """#

    func testInPlaceReconfigurationClosesStaleConnectionsAndKeepsPort() async throws {
        guard let path = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: path), directory: directory)
        let upstream = try LoopbackProxy.freePort()
        let first = Data("""
        {"mode":"rule","log-level":"silent","find-process-mode":"off",
         "proxies":[{"name":"vpn","type":"http","server":"127.0.0.1","port":\(upstream)}],
         "rule":["MATCH,vpn"]}
        """.utf8)
        let second = Data("""
        {"mode":"rule","log-level":"silent","find-process-mode":"off",
         "proxies":[{"name":"vpn","type":"http","server":"127.0.0.1","port":\(upstream)}],
         "rule":["MATCH,REJECT"]}
        """.utf8)

        let ready = Pipe()
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = ["-u", "-c", Self.staleConnectionProbe, String(upstream)]
        holder.standardOutput = ready
        holder.standardError = FileHandle.nullDevice
        do {
            let port = try await runtime.replace(configuration: first)
            holder.arguments?.append(String(port))
            try holder.run()
            let line = String(decoding: ready.fileHandleForReading.availableData, as: UTF8.self)
            XCTAssertTrue(line.contains("CONNECTED"), line)
            let updated = try await runtime.replace(configuration: second) { _, _ in
                XCTFail("In-place reload must not reactivate system proxy")
            }
            XCTAssertEqual(updated, port)
            holder.waitUntilExit()
            XCTAssertEqual(holder.terminationStatus, 0)
        } catch {
            if holder.isRunning { holder.terminate() }
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

    private static let staleConnectionProbe = #"""
    import socket, sys
    upstream_port, proxy_port = int(sys.argv[1]), int(sys.argv[2])
    with socket.socket() as upstream:
        upstream.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        upstream.bind(('127.0.0.1', upstream_port))
        upstream.listen()
        upstream.settimeout(5)
        with socket.create_connection(('127.0.0.1', proxy_port), timeout=3) as client:
            client.settimeout(5)
            client.sendall(b'CONNECT keepalive.test:443 HTTP/1.1\r\nHost: keepalive.test:443\r\n\r\n')
            conn, _ = upstream.accept()
            with conn:
                conn.settimeout(5)
                assert conn.recv(512).startswith(b'CONNECT keepalive.test:443 ')
                conn.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
                assert b'200' in client.recv(512)
                print('CONNECTED', flush=True)
                sys.stdout.close()
                # Reconfigure must close this stale tunnel connection promptly.
                data = client.recv(64)
                assert data == b'', f'Expected EOF after reload, got {data!r}'
    """#

    func testUnsupportedUDPDoesNotReachDirectListenerForVPNDomain() async throws {
        guard let path = ProcessInfo.processInfo.environment["CUSTOMVPN_TEST_CORE"] else {
            throw XCTSkip("Set CUSTOMVPN_TEST_CORE to the non-privileged workspace core")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = NativeLocalRuntime(executable: URL(fileURLWithPath: path), directory: directory)
        let config = try NativeRouting.compose(
            configuration: [
                "mode": "rule", "rule": ["MATCH,VPN"],
                "hosts": ["guard.test": ["127.0.0.1"], "allowed.test": ["127.0.0.1"]],
                "proxies": [["name": "tcp", "type": "http", "server": "127.0.0.1", "port": 1]],
                "proxy-groups": [["name": "VPN", "type": "select", "proxies": ["tcp"]]]
            ],
            siteRules: [["domain": "guard.test", "route": "vpn"], ["domain": "allowed.test", "route": "direct"]],
            appRules: [], onlyListed: true, zapretAvailable: false, zapretRunning: false, automatic: false, manualRoutes: [:]
        )
        do {
            let port = try await runtime.replace(configuration: JSONSerialization.data(withJSONObject: config))
            try await Self.runProbe(Self.udpProbe, arguments: [String(port)])
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
    }

    private static func runProbe(_ source: String, arguments: [String]) async throws {
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        client.arguments = ["-c", source] + arguments
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            client.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try client.run() }
            catch { continuation.resume(throwing: error) }
        }
        XCTAssertEqual(status, 0)
    }

    private static let udpProbe = #"""
    import socket, struct, sys

    proxy = ('127.0.0.1', int(sys.argv[1]))
    def delivered(domain):
        with socket.socket(type=socket.SOCK_DGRAM) as sink, socket.socket(type=socket.SOCK_DGRAM) as source, socket.create_connection(proxy, timeout=3) as control:
            sink.bind(('127.0.0.1', 0))
            sink.settimeout(1)
            control.sendall(b'\x05\x01\x00')
            assert control.recv(2) == b'\x05\x00'
            control.sendall(b'\x05\x03\x00\x01' + bytes(6))  # SOCKS5 UDP ASSOCIATE
            assert control.recv(128)[:2] == b'\x05\x00'
            target = bytes([3, len(domain)]) + domain + struct.pack('!H', sink.getsockname()[1])
            source.sendto(bytes(3) + target + b'probe', proxy)
            try:
                return sink.recv(512) == b'probe'
            except socket.timeout:
                return False

    assert delivered(b'allowed.test'), 'DIRECT control packet did not arrive'
    assert not delivered(b'guard.test'), 'VPN-only packet escaped via DIRECT'
    """#

    private static func profile(port: Int) -> String {
        """
        log-level: error
        proxies:
          - { name: node, type: http, server: 127.0.0.1, port: \(port) }
        proxy-groups:
          - { name: VPN, type: select, proxies: [node] }
        rules:
          - MATCH,VPN
        """
    }

    private static func fetch(_ url: String, via port: UInt16) throws -> String {
        let process = Process()
        let result = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["--noproxy", "", "--fail", "--silent", "--max-time", "4", "--proxy", "http://127.0.0.1:\(port)", url]
        process.standardOutput = result
        try process.run()
        let response = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return response
    }

    private static let proxyFixture = #"""
    import json, socketserver, threading, time

    class Proxy(socketserver.StreamRequestHandler):
        def request_line(self):
            line = self.rfile.readline()
            while self.rfile.readline() not in (b'\r\n', b'\n', b''):
                pass
            return line

        def handle(self):
            self.connection.settimeout(4)
            if not self.request_line().startswith(b'CONNECT '):
                return
            self.wfile.write(b'HTTP/1.1 200 Connection established\r\n\r\n')
            self.wfile.flush()
            request = self.request_line()
            slot = self.server.slot
            status = b'503 Unavailable' if (b'/health/youtube' in request and slot == b'MAIN') or (b'/health/discord' in request and slot == b'RESERV') else b'200 OK'
            # The core reports integer milliseconds, so give the probe a measurable response time.
            time.sleep(0.005)
            self.wfile.write(b'HTTP/1.1 ' + status + b'\r\nContent-Length: ' + str(len(slot)).encode() + b'\r\nConnection: close\r\n\r\n' + slot)

    servers = []
    for slot in [b'MAIN', b'RESERV']:
        server = socketserver.ThreadingTCPServer(('127.0.0.1', 0), Proxy)
        server.slot = slot
        threading.Thread(target=server.serve_forever, daemon=True).start()
        servers.append(server)
    print(json.dumps([server.server_address[1] for server in servers]), flush=True)
    threading.Event().wait()
    """#
}

private final class TunnelRollbackState: @unchecked Sendable {
    private let lock = NSLock()
    private let eventsFile: URL
    private var rollbackDelayPolls = 0

    init(eventsFile: URL) { self.eventsFile = eventsFile }

    private func counts() -> (starts: Int, stops: Int) {
        let text = (try? String(contentsOf: eventsFile, encoding: .utf8)) ?? ""
        let lines = text.split(whereSeparator: \.isNewline)
        return (lines.filter { $0 == "start" }.count, lines.filter { $0 == "stop" }.count)
    }

    var recordedDelayPolls: Int {
        lock.lock()
        defer { lock.unlock() }
        return rollbackDelayPolls
    }

    func routes() -> Set<String> {
        let (starts, stops) = counts()
        if starts == 1 && stops == 0 {
            return ["utun9"]
        }
        if starts >= 3 {
            lock.lock()
            defer { lock.unlock() }
            if rollbackDelayPolls < 3 {
                rollbackDelayPolls += 1
                return []
            }
            return ["utun9"]
        }
        return []
    }

    func verifyPort() -> Bool {
        counts().starts != 2
    }
}
