import Darwin
import Foundation
import XCTest
@testable import NativeCore

final class CoreSessionTests: XCTestCase {
    private var scratchDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoreSessionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratchDirectory {
            try? FileManager.default.removeItem(at: scratchDirectory)
        }
        scratchDirectory = nil
        try super.tearDownWithError()
    }

    private func makeHomeDirectory() throws -> URL {
        let url = scratchDirectory.appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeScript(named name: String, header: String, body: String) throws -> URL {
        let url = scratchDirectory.appendingPathComponent(name)
        try Data((header + "\n" + body).utf8).write(to: url)
        XCTAssertEqual(Darwin.chmod(url.path, mode_t(0o700)), 0)
        return url
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testLaunchPrivateSocketConfigInitClashAndCleanup() async throws {
        let homeDir = try makeHomeDirectory()
        let executable = try writeScript(named: "fake-core-contract", header: "#!/usr/bin/env python3", body: """
        import json, os, socket, stat, sys

        sys.stdout.buffer.write(b"O" * 150000)
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(b"E" * 150000)
        sys.stderr.buffer.flush()

        sock_path = sys.argv[1]
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sock_path)

        buf = b""
        while True:
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            req = json.loads(line.decode("utf-8"))
            sock_dir = os.path.dirname(sock_path)
            reply = {
                "id": req["id"],
                "method": req["method"],
                "code": 0,
                "data": {
                    "argv": sys.argv,
                    "safe_paths": os.environ.get("SAFE_PATHS"),
                    "socket_dir": sock_dir,
                    "dir_mode": stat.S_IMODE(os.stat(sock_dir).st_mode),
                    "pid": os.getpid(),
                    "has_data_key": "data" in req,
                    "data_is_null": req.get("data") is None,
                    "received_data": req.get("data"),
                },
            }
            sock.sendall((json.dumps(reply) + "\\n").encode("utf-8"))
        """)

        let session = try await CoreSession.launch(executable: executable, homeDirectory: homeDir)
        let initPayload = #"{"home-dir":"\#(homeDir.path)","version":1}"#
        let initData = try await session.request("initClash", payload: initPayload)
        XCTAssertNotEqual(initData.last, 0x0A)

        let initJSON = try decodeJSON(initData)
        XCTAssertEqual(initJSON["method"] as? String, "initClash")
        XCTAssertEqual(initJSON["code"] as? Int, 0)

        let info = try XCTUnwrap(initJSON["data"] as? [String: Any])
        let argv = try XCTUnwrap(info["argv"] as? [String])
        XCTAssertEqual(argv.count, 2)
        XCTAssertNil(Int(argv[1]))
        XCTAssertEqual(info["safe_paths"] as? String, homeDir.path)
        XCTAssertEqual(info["dir_mode"] as? Int, 0o700)
        XCTAssertEqual(info["received_data"] as? String, initPayload)

        let socketDir = try XCTUnwrap(info["socket_dir"] as? String)
        let childPID = pid_t(try XCTUnwrap(info["pid"] as? Int))

        let nilData = try await session.request("getVersion")
        let nilInfo = try XCTUnwrap(try decodeJSON(nilData)["data"] as? [String: Any])
        XCTAssertEqual(nilInfo["has_data_key"] as? Bool, true)
        XCTAssertEqual(nilInfo["data_is_null"] as? Bool, true)

        await session.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketDir))
        XCTAssertNotEqual(Darwin.kill(childPID, 0), 0)
    }

    func testFragmentedResponseWithUnsolicitedMessageAndNonZeroCode() async throws {
        let homeDir = try makeHomeDirectory()
        let executable = try writeScript(named: "fake-core-frag", header: "#!/usr/bin/env python3", body: """
        import json, socket, sys, time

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
            if req["method"] == "fail":
                reply = {"id": req["id"], "method": "fail", "data": "err", "code": 5}
                sock.sendall((json.dumps(reply) + "\\n").encode())
            else:
                msg = (json.dumps({"id": "", "method": "message", "data": "log"}) + "\\n").encode()
                reply = (json.dumps({"id": req["id"], "method": req["method"], "data": "ok", "code": 0}) + "\\n").encode()
                sock.sendall(msg[:12])
                time.sleep(0.02)
                sock.sendall(msg[12:] + reply[:14])
                time.sleep(0.02)
                sock.sendall(reply[14:])
        """)

        let session = try await CoreSession.launch(executable: executable, homeDirectory: homeDir)
        let okData = try await session.request("ping")
        XCTAssertEqual(try decodeJSON(okData)["data"] as? String, "ok")

        do {
            _ = try await session.request("fail")
            XCTFail("Expected rpcFailed for non-zero code")
        } catch CoreSessionError.rpcFailed(let method, let code, _) {
            XCTAssertEqual(method, "fail")
            XCTAssertEqual(code, 5)
        }

        await session.close()
    }

    func testBatchRequestsHandleOutOfOrderResponsesAndStreamCallbacks() async throws {
        let homeDir = try makeHomeDirectory()
        let executable = try writeScript(named: "fake-core-batch", header: "#!/usr/bin/env python3", body: """
        import json, socket, sys

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])

        buf = b""
        reqs = []
        while len(reqs) < 4:
            chunk = sock.recv(4096)
            if not chunk:
                sys.exit(0)
            buf += chunk
            while b"\\n" in buf:
                line, buf = buf.split(b"\\n", 1)
                reqs.append(json.loads(line.decode("utf-8")))

        # Interleave an unsolicited message and reply in reverse order.
        sock.sendall((json.dumps({"id": "", "method": "message", "data": "noise"}) + "\\n").encode())
        for req in reversed(reqs):
            reply = {"id": req["id"], "method": req["method"], "data": req["data"], "code": 0}
            sock.sendall((json.dumps(reply) + "\\n").encode())
        """)

        let session = try await CoreSession.launch(executable: executable, homeDirectory: homeDir)
        let streamed = LockedList<Int>()
        let responses = try await session.requestBatch(
            "asyncTestDelay",
            payloads: ["p0", "p1", "p2", "p3"],
            timeout: 2.0
        ) { index, _ in
            streamed.append(index)
        }
        XCTAssertEqual(responses.count, 4)
        for (index, result) in responses.enumerated() {
            let data = try result.get()
            XCTAssertEqual(try decodeJSON(data)["data"] as? String, "p\(index)")
        }
        XCTAssertEqual(streamed.values, [3, 2, 1, 0])
        await session.close()
    }

    func testBatchNonZeroCodePreservesOtherResultsAndKeepsSessionSynced() async throws {
        let homeDir = try makeHomeDirectory()
        let executable = try writeScript(named: "fake-core-batch-partial-error", header: "#!/usr/bin/env python3", body: """
        import json, socket, sys

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])

        buf = b""
        def read_req():
            global buf
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            return json.loads(line.decode("utf-8"))

        reqs = [read_req() for _ in range(4)]
        # Send the failing item FIRST, interleave noise, then send the remaining items.
        sock.sendall((json.dumps({"id": reqs[1]["id"], "method": reqs[1]["method"], "data": "boom", "code": 42}) + "\\n").encode())
        sock.sendall((json.dumps({"id": "", "method": "message", "data": "push"}) + "\\n").encode())
        for idx in (0, 3, 2):
            r = reqs[idx]
            sock.sendall((json.dumps({"id": r["id"], "method": r["method"], "data": r["data"], "code": 0}) + "\\n").encode())

        # Serve a follow-up RPC on the same session to verify the socket stayed in sync.
        nxt = read_req()
        sock.sendall((json.dumps({"id": nxt["id"], "method": nxt["method"], "data": "alive", "code": 0}) + "\\n").encode())
        """)

        let session = try await CoreSession.launch(executable: executable, homeDirectory: homeDir)
        let streamed = LockedList<Int>()
        let responses = try await session.requestBatch(
            "asyncTestDelay",
            payloads: ["p0", "p1", "p2", "p3"],
            timeout: 2.0
        ) { index, _ in
            streamed.append(index)
        }
        XCTAssertEqual(responses.count, 4)
        XCTAssertEqual(try decodeJSON(try responses[0].get())["data"] as? String, "p0")
        switch responses[1] {
        case .success:
            XCTFail("Expected failure for batch element 1")
        case .failure(let error):
            guard case .rpcFailed(let method, let code, _) = error else {
                XCTFail("Unexpected error for batch element 1: \(error)")
                return
            }
            XCTAssertEqual(method, "asyncTestDelay")
            XCTAssertEqual(code, 42)
        }
        XCTAssertEqual(try decodeJSON(try responses[2].get())["data"] as? String, "p2")
        XCTAssertEqual(try decodeJSON(try responses[3].get())["data"] as? String, "p3")
        XCTAssertEqual(streamed.values, [1, 0, 3, 2])

        let followUp = try await session.request("ping")
        XCTAssertEqual(try decodeJSON(followUp)["data"] as? String, "alive")
        await session.close()
    }

    func testCancelledRPCDoesNotKillCoreAndSkipsLateAbandonedResponse() async throws {
        let homeDir = try makeHomeDirectory()
        let slowStarted = scratchDirectory.appendingPathComponent("slow-started.marker")
        let releaseSlow = scratchDirectory.appendingPathComponent("release-slow.marker")
        let slowReplied = scratchDirectory.appendingPathComponent("slow-replied.marker")
        let executable = try writeScript(named: "fake-core-cancel", header: "#!/usr/bin/env python3", body: """
        import json, os, socket, sys, threading, time

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])
        send_lock = threading.Lock()

        def send_json(obj):
            raw = (json.dumps(obj) + "\\n").encode("utf-8")
            with send_lock:
                sock.sendall(raw)

        def handle_slow(req):
            open("\(slowStarted.path)", "w").close()
            while not os.path.exists("\(releaseSlow.path)"):
                time.sleep(0.01)
            send_json({"id": req["id"], "method": req["method"], "data": "late", "code": 7})
            open("\(slowReplied.path)", "w").close()

        buf = b""
        while True:
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            req = json.loads(line.decode("utf-8"))
            if req["method"] == "slow":
                threading.Thread(target=handle_slow, args=(req,), daemon=True).start()
            else:
                send_json({"id": req["id"], "method": req["method"], "data": req.get("data") or "ok", "code": 0})
        """)

        let session = try await CoreSession.launch(executable: executable, homeDirectory: homeDir)
        let cancelledTask = Task {
            try await session.request("slow", timeout: 5.0)
        }
        try await waitForFile(slowStarted)
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        // Core must still be alive and responsive immediately after cancellation.
        let fast = try await session.request("ping", payload: "fast-1", timeout: 2.0)
        XCTAssertEqual(try decodeJSON(fast)["data"] as? String, "fast-1")

        // Let the abandoned slow response land in the socket buffer, then issue another RPC.
        FileManager.default.createFile(atPath: releaseSlow.path, contents: Data())
        try await waitForFile(slowReplied)

        let afterLate = try await session.request("echo", payload: "still-alive", timeout: 2.0)
        XCTAssertEqual(try decodeJSON(afterLate)["data"] as? String, "still-alive")
        await session.close()
    }

    func testConcurrentRPCsQueueInFIFOOrderAndQueuedCancelDoesNotCloseSession() async throws {
        let homeDir = try makeHomeDirectory()
        let firstStarted = scratchDirectory.appendingPathComponent("fifo-first.marker")
        let releaseFirst = scratchDirectory.appendingPathComponent("fifo-release.marker")
        let executable = try writeScript(named: "fake-core-fifo", header: "#!/usr/bin/env python3", body: """
        import json, os, socket, sys, time

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])

        order = []
        buf = b""
        while True:
            while b"\\n" not in buf:
                chunk = sock.recv(4096)
                if not chunk:
                    sys.exit(0)
                buf += chunk
            line, buf = buf.split(b"\\n", 1)
            req = json.loads(line.decode("utf-8"))
            tag = req.get("data")
            order.append(tag)
            if tag == "first":
                open("\(firstStarted.path)", "w").close()
                while not os.path.exists("\(releaseFirst.path)"):
                    time.sleep(0.01)
            reply = {"id": req["id"], "method": req["method"], "data": {"tag": tag, "order": list(order)}, "code": 0}
            sock.sendall((json.dumps(reply) + "\\n").encode("utf-8"))
        """)

        let session = try await CoreSession.launch(executable: executable, homeDirectory: homeDir)
        let firstTask = Task { try await session.request("step", payload: "first", timeout: 5.0) }
        try await waitForFile(firstStarted)

        let secondTask = Task { try await session.request("step", payload: "second", timeout: 5.0) }
        try await Task.sleep(nanoseconds: 40_000_000)

        let queuedCancelTask = Task { try await session.request("step", payload: "cancelled", timeout: 5.0) }
        try await Task.sleep(nanoseconds: 40_000_000)
        queuedCancelTask.cancel()
        do {
            _ = try await queuedCancelTask.value
            XCTFail("Expected queued task cancellation")
        } catch is CancellationError {}

        let thirdTask = Task { try await session.request("step", payload: "third", timeout: 5.0) }
        try await Task.sleep(nanoseconds: 40_000_000)

        FileManager.default.createFile(atPath: releaseFirst.path, contents: Data())

        let r1 = try decodeJSON(try await firstTask.value)["data"] as? [String: Any]
        let r2 = try decodeJSON(try await secondTask.value)["data"] as? [String: Any]
        let r3 = try decodeJSON(try await thirdTask.value)["data"] as? [String: Any]

        XCTAssertEqual(r1?["tag"] as? String, "first")
        XCTAssertEqual(r2?["tag"] as? String, "second")
        XCTAssertEqual(r3?["tag"] as? String, "third")
        XCTAssertEqual(r3?["order"] as? [String], ["first", "second", "third"])
        await session.close()
    }

    private func waitForFile(_ url: URL, timeout: TimeInterval = 3.0) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !FileManager.default.fileExists(atPath: url.path) {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                XCTFail("Timed out waiting for \(url.lastPathComponent)")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testTimeoutOversizeAndDisconnectCleanup() async throws {
        let homeDir = try makeHomeDirectory()

        let marker = scratchDirectory.appendingPathComponent("hang-marker.txt")
        let hangScript = try writeScript(named: "hang-no-connect", header: "#!/bin/sh", body: """
        printf '%s\\n%s\\n' "$$" "$1" > "\(marker.path)"
        exec sleep 30
        """)
        do {
            _ = try await CoreSession.launch(executable: hangScript, homeDirectory: homeDir, connectTimeout: 0.25)
            XCTFail("Expected connectTimedOut")
        } catch CoreSessionError.connectTimedOut {}

        if let text = try? String(contentsOf: marker, encoding: .utf8) {
            let lines = text.split(separator: "\n").map(String.init)
            if lines.count >= 2 {
                if let pid = pid_t(lines[0]) { XCTAssertNotEqual(Darwin.kill(pid, 0), 0) }
                let dir = URL(fileURLWithPath: lines[1]).deletingLastPathComponent().path
                XCTAssertFalse(FileManager.default.fileExists(atPath: dir))
            }
        }

        let slowCore = try writeScript(named: "slow-core", header: "#!/usr/bin/env python3", body: """
        import json, socket, sys
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])
        _ = sock.recv(4096)
        event = (json.dumps({"id": "", "method": "message", "data": None, "code": 0}) + "\\n").encode()
        try:
            while True:
                sock.sendall(event * 256)
        except OSError:
            pass
        """)
        let slowSession = try await CoreSession.launch(
            executable: slowCore,
            homeDirectory: homeDir,
            connectTimeout: 2.0,
            requestTimeout: 0.15
        )
        do {
            _ = try await slowSession.request("slow")
            XCTFail("Expected requestTimedOut")
        } catch CoreSessionError.requestTimedOut {}
        await slowSession.close()

        let dropCore = try writeScript(named: "drop-core", header: "#!/usr/bin/env python3", body: """
        import socket, sys
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])
        _ = sock.recv(4096)
        sock.close()
        """)
        let dropSession = try await CoreSession.launch(executable: dropCore, homeDirectory: homeDir)
        do {
            _ = try await dropSession.request("drop")
            XCTFail("Expected disconnected")
        } catch CoreSessionError.disconnected {}
        await dropSession.close()

        let bigCore = try writeScript(named: "big-core", header: "#!/usr/bin/env python3", body: """
        import json, socket, sys
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(sys.argv[1])
        req = json.loads(sock.recv(4096).decode().splitlines()[0])
        sock.sendall((json.dumps({"id": req["id"], "method": req["method"], "data": "X" * 512, "code": 0}) + "\\n").encode())
        """)
        let bigSession = try await CoreSession.launch(
            executable: bigCore,
            homeDirectory: homeDir,
            connectTimeout: 2.0,
            requestTimeout: 2.0,
            maxFrameBytes: 256
        )
        do {
            _ = try await bigSession.request("big")
            XCTFail("Expected frameTooLarge")
        } catch CoreSessionError.frameTooLarge {}
        await bigSession.close()
    }

    func testUnsafeExecutableRejected() async throws {
        let homeDir = try makeHomeDirectory()

        let missing = scratchDirectory.appendingPathComponent("missing")
        do {
            _ = try await CoreSession.launch(executable: missing, homeDirectory: homeDir)
            XCTFail("Expected invalidExecutable for missing file")
        } catch CoreSessionError.invalidExecutable {}

        do {
            _ = try await CoreSession.launch(executable: homeDir, homeDirectory: homeDir)
            XCTFail("Expected invalidExecutable for directory")
        } catch CoreSessionError.invalidExecutable {}

        let nonExec = scratchDirectory.appendingPathComponent("non-exec")
        try Data("x".utf8).write(to: nonExec)
        XCTAssertEqual(Darwin.chmod(nonExec.path, mode_t(0o600)), 0)
        do {
            _ = try await CoreSession.launch(executable: nonExec, homeDirectory: homeDir)
            XCTFail("Expected invalidExecutable for non-executable")
        } catch CoreSessionError.invalidExecutable {}

        let realExec = try writeScript(named: "real-exec", header: "#!/bin/sh", body: "exit 0")
        let link = scratchDirectory.appendingPathComponent("link-exec")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realExec)
        do {
            _ = try await CoreSession.launch(executable: link, homeDirectory: homeDir)
            XCTFail("Expected invalidExecutable for symlink")
        } catch CoreSessionError.invalidExecutable {}

        let setuid = try writeScript(named: "setuid-exec", header: "#!/bin/sh", body: "exit 0")
        if Darwin.chmod(setuid.path, mode_t(0o4700)) == 0 {
            var st = stat()
            if Darwin.lstat(setuid.path, &st) == 0 && (st.st_mode & mode_t(S_ISUID)) != 0 {
                do {
                    _ = try await CoreSession.launch(executable: setuid, homeDirectory: homeDir)
                    XCTFail("Expected invalidExecutable for setuid")
                } catch CoreSessionError.invalidExecutable {}
            }
        }
    }
}

private final class LockedList<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    var values: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }
}
