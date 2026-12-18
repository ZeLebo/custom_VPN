import Darwin
import Foundation

enum NativeProviderCache {
    static let path = "profiles/providers"
    private static let maximumFileBytes = 16 * 1024 * 1024
    private static let maximumTotalBytes = 64 * 1024 * 1024

    static func paths(from configuration: Data) throws -> Set<String> {
        guard let config = try JSONSerialization.jsonObject(with: configuration) as? [String: Any] else { return [] }
        let value = ["proxy-providers", "rule-providers"].flatMap { key in
            (config[key] as? [String: [String: Any]] ?? [:]).values
        }
        return Set(value.compactMap { provider in
            guard provider["type"] as? String == "http", let fullPath = provider["path"] as? String,
                  fullPath.hasPrefix(path + "/") else { return nil }
            let relative = String(fullPath.dropFirst(path.count + 1))
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard components.count == 3, !components[0].isEmpty, components[0].count <= 128,
                  components[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
                  components[1] == "proxies" || components[1] == "rules", components[2].count == 32,
                  components[2].allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            return relative
        })
    }

    static func copy(_ paths: Set<String>, from sources: [URL], into destination: URL) throws {
        let manager = FileManager.default
        var remaining = maximumTotalBytes
        for path in paths.sorted().prefix(4_096) {
            let target = destination.appendingPathComponent(path)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            for source in sources {
                guard let data = read(path, from: source, limit: min(remaining, maximumFileBytes)) else { continue }
                try data.write(to: target, options: .atomic)
                remaining -= data.count
                break
            }
        }
    }

    private static func read(_ path: String, from source: URL, limit: Int) -> Data? {
        guard limit > 0 else { return nil }
        let components = path.split(separator: "/").map(String.init)
        let options = O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        var folder = open(source.path, options | O_DIRECTORY)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        for component in components.dropLast() {
            let child = openat(folder, component, options | O_DIRECTORY)
            guard child >= 0 else { return nil }
            close(folder)
            folder = child
        }
        guard let name = components.last else { return nil }
        let file = openat(folder, name, options | O_NONBLOCK)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(file, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size > 0, attributes.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count == attributes.st_size else { return nil }
        return data
    }
}
