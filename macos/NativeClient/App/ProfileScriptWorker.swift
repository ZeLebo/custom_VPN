import Darwin
import Foundation
import NativeCore

enum ProfileScriptWorker {
    static func evaluate(_ documents: [Data], source: String, executable: URL) async throws -> [Data] {
        guard source.utf8.count <= NativeProfileScript.maximumSourceBytes else { throw Failure.tooLarge }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("script.js")
        try source.write(to: script, atomically: true, encoding: .utf8)
        var evaluated: [Data] = []
        for document in documents {
            try Task.checkCancellation()
            guard document.count <= NativeProfileScript.maximumConfigurationBytes else { throw Failure.tooLarge }
            let config = directory.appendingPathComponent("config.json")
            let output = directory.appendingPathComponent("output.json")
            try document.write(to: config, options: .atomic)
            try Data().write(to: output, options: .atomic)
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--profile-script-worker", script.path, config.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = handle
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            do {
                while process.isRunning {
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
            } catch {
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
                await Task.detached { process.waitUntilExit() }.value
                throw error
            }
            guard process.terminationStatus == 0 else { throw Failure.rejected }
            let result = try Data(contentsOf: output)
            guard result.count <= NativeProfileScript.maximumConfigurationBytes else { throw Failure.tooLarge }
            evaluated.append(result)
        }
        return evaluated
    }

    static func run(script: String, configuration: String) async throws {
        guard getuid() == geteuid(), geteuid() != 0 else { throw Failure.rejected }
        var cpu = rlimit(rlim_cur: 2, rlim_max: 2)
        var output = rlimit(rlim_cur: rlim_t(NativeProfileScript.maximumConfigurationBytes), rlim_max: rlim_t(NativeProfileScript.maximumConfigurationBytes))
        guard setrlimit(RLIMIT_CPU, &cpu) == 0, setrlimit(RLIMIT_FSIZE, &output) == 0 else { throw Failure.rejected }
        let result = try await Task.detached {
            let scriptData = try read(script, limit: NativeProfileScript.maximumSourceBytes)
            guard let source = String(data: scriptData, encoding: .utf8) else { throw Failure.rejected }
            let document = try read(configuration, limit: NativeProfileScript.maximumConfigurationBytes)
            return try NativeProfileScript.evaluateInIsolatedWorker(source: source, configuration: document)
        }.value
        try FileHandle.standardOutput.write(contentsOf: result)
    }

    private static func read(_ path: String, limit: Int) throws -> Data {
        let stream = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? stream.close() }
        let data = try stream.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Failure.tooLarge }
        return data
    }

    private enum Failure: LocalizedError {
        case timeout, rejected, tooLarge
        var errorDescription: String? {
            switch self {
            case .timeout: return "Скрипт профиля превысил лимит выполнения"
            case .rejected: return "Скрипт профиля не вернул конфигурацию"
            case .tooLarge: return "Скрипт или его конфигурация превышает лимит размера"
            }
        }
    }
}
