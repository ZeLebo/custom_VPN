import Foundation
import NativeCore
import XCTest

final class NativeProfileScriptTests: XCTestCase {
    func testMainReceivesLegacyConfigurationAsData() async throws {
        let input = Data(#"{"rule":["MATCH,DIRECT"],"proxy-providers":null,"__proto__":{"marker":"данные"}}"#.utf8)
        let output = try await evaluate(
            #"""
            const main = function(config) {
                "use strict";
                config.rules.unshift("DOMAIN,example.test,DIRECT");
                config["proxy-providers"].fixture = { type: "inline" };
                return {
                    ...config,
                    marker: config["__proto__"].marker,
                    prototypeIntact: Object.getPrototypeOf(config) === Object.prototype,
                    bareCall: this === undefined
                };
            };
            """#,
            input: input
        )
        XCTAssertEqual(output["rules"] as? [String], ["DOMAIN,example.test,DIRECT", "MATCH,DIRECT"])
        XCTAssertNil(output["rule"])
        XCTAssertEqual(output["proxy-providers"] as? [String: [String: String]], ["fixture": ["type": "inline"]])
        XCTAssertEqual(output["marker"] as? String, "данные")
        XCTAssertEqual(output["prototypeIntact"] as? Bool, true)
        XCTAssertEqual(output["bareCall"] as? Bool, true)
        XCTAssertEqual(try dictionary(input)["rule"] as? [String], ["MATCH,DIRECT"])
    }

    func testNullAndUndefinedKeepNormalizedInputWithoutScriptMutations() async throws {
        for returnValue in ["null", "undefined"] {
            let output = try await evaluate("""
            function main(config) {
                config.rules = ["MATCH,REJECT"];
                config["proxy-providers"].mutated = true;
                return \(returnValue);
            }
            """, input: Data(#"{"rule":["MATCH,DIRECT"]}"#.utf8))
            XCTAssertEqual(output["rules"] as? [String], ["MATCH,DIRECT"])
            XCTAssertEqual(output["proxy-providers"] as? [String: Bool], [:])
        }
    }

    func testContextHasNoHostBridgesAndIsFreshPerRequest() async throws {
        _ = try await evaluate("globalThis.onlyInFirstRequest = true; function main(config) { return config; }")
        let output = try await evaluate("""
        function main() {
            return {
                available: [typeof onlyInFirstRequest, typeof fetch, typeof XMLHttpRequest,
                    typeof WebSocket, typeof process, typeof require, typeof readFile,
                    typeof ObjC, typeof sendMessage, typeof std, typeof os]
            };
        }
        """)
        XCTAssertEqual(output["available"] as? [String], Array(repeating: "undefined", count: 11))
    }

    func testScriptAndResultFailuresAreExplicit() async throws {
        for source in ["function main(", "throw 'top-level';", "function main() { throw 'invocation'; }"] {
            await assertFailure(.scriptFailed, source: source)
        }
        await assertFailure(.missingMain, source: "const main = 42;")
        for source in [
            "function main() { return [1, 2]; }",
            "function main() { return 'plain string'; }",
            "async function main() { return {}; }",
            "function main() { const cycle = {}; cycle.self = cycle; return cycle; }",
            "function main() { return { toJSON() { return []; } }; }"
        ] {
            await assertFailure(.invalidResult, source: source)
        }
    }

    func testInputAndOutputByteLimits() async throws {
        let source = String(repeating: "é", count: NativeProfileScript.maximumSourceBytes / 2 + 1)
        await assertFailure(.sourceTooLarge, source: source)
        let limit = NativeProfileScript.maximumConfigurationBytes
        let input = Data(repeating: 0x20, count: limit + 1)
        await assertFailure(.configurationTooLarge, source: "", input: input)

        for (character, count) in [("x", limit), ("é", limit / 2 + 1)] {
            await assertFailure(.resultTooLarge, source: """
            function main() { return { value: "\(character)".repeat(\(count)) }; }
            """)
        }
    }

    func testInvalidProfileJSONIsRejectedBeforeScriptRuns() async throws {
        let utf16 = Data([0x7B, 0, 0x7D, 0])
        for input in [Data("[]".utf8), Data("{".utf8), Data([0xFF]), utf16] {
            await assertFailure(.invalidConfiguration, source: "throw 'must not run';", input: input)
        }
    }

    @MainActor
    func testMainThreadIsRejected() {
        XCTAssertThrowsError(try NativeProfileScript.evaluateInIsolatedWorker(
            source: "throw 'must not run';", configuration: Data("{}".utf8)
        )) { error in
            XCTAssertEqual(error as? NativeProfileScript.Failure, .requiresBackgroundThread)
        }
    }

    private func evaluate(_ source: String, input: Data = Data("{}".utf8)) async throws -> [String: Any] {
        try dictionary(await run(source, input: input))
    }

    private func run(_ source: String, input: Data) async throws -> Data {
        try await Task.detached {
            try NativeProfileScript.evaluateInIsolatedWorker(source: source, configuration: input)
        }.value
    }

    private func dictionary(_ input: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
    }

    private func assertFailure(
        _ expected: NativeProfileScript.Failure, source: String, input: Data = Data("{}".utf8),
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await run(source, input: input)
            XCTFail("Expected \(expected.rawValue)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeProfileScript.Failure, expected, file: file, line: line)
        }
    }
}
