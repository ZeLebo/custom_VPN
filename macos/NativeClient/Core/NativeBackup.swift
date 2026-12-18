import Darwin
import Foundation
import zlib

/// Works with caller-provided, isolated copies of the legacy home and rules directories.
public struct NativeBackup {
    public enum RecoveryOption: Sendable { case all, onlyProfiles }

    public struct Inspection: Equatable, Sendable {
        public let profileFileCount: Int
        public let ruleFiles: [String]
        public let hasLegacyClashConfig: Bool
    }

    public enum BackupError: Error, Equatable {
        case invalidZIP
        case unsupportedZIP
        case unsafePath
        case unexpectedEntry
        case conflictingEntries
        case limitExceeded
        case invalidConfig
        case invalidRules
        case invalidSource
        case destinationExists
        case fileSystem
    }

    private static let rules = [
        "app-rules.json", "site-rules.json", "vpn-slots.json", "site-dependencies.json"
    ]
    private static let maxEntries = 4_096
    private static let maxFile = 16 * 1024 * 1024
    private static let maxExpanded = 64 * 1024 * 1024
    static let maxZIP = 72 * 1024 * 1024

    private let homeDirectory: URL
    private let rulesDirectory: URL

    public init(homeDirectory: URL, rulesDirectory: URL) {
        self.homeDirectory = homeDirectory
        self.rulesDirectory = rulesDirectory
    }

    /// The home copy must contain config.json. The profiles tree and rule files are optional.
    public func exportZIP() throws -> Data {
        let home = try Self.openDirectory(homeDirectory)
        defer { close(home) }
        let rules = try Self.openDirectory(rulesDirectory)
        defer { close(rules) }

        var files: [String: Data] = [:]
        var total = 0

        func add(_ descriptor: Int32, named name: String) throws {
            guard files.count < Self.maxEntries else { throw BackupError.limitExceeded }
            guard files[name] == nil else { throw BackupError.conflictingEntries }
            let bytes = try Self.readFile(descriptor, limit: min(Self.maxFile, Self.maxExpanded - total))
            total += bytes.count
            files[name] = bytes
        }

        func addIfPresent(_ name: String, from directory: Int32, as path: String) throws {
            let descriptor = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 && errno == ENOENT { return }
            guard descriptor >= 0 else { throw BackupError.invalidSource }
            defer { close(descriptor) }
            try add(descriptor, named: path)
        }

        var visited = 0
        func addProfiles(_ descriptor: Int32, under prefix: String) throws {
            let copy = dup(descriptor)
            guard copy >= 0 else { throw BackupError.fileSystem }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw BackupError.fileSystem
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw BackupError.fileSystem }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name else { throw BackupError.unsafePath }
                if name == "." || name == ".." { continue }
                try Self.validateComponent(name)
                let path = prefix + "/" + name
                _ = try Self.components(path)
                visited += 1
                guard visited <= Self.maxEntries else { throw BackupError.limitExceeded }
                let child = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw BackupError.invalidSource }
                defer { close(child) }
                if try Self.fileStatus(child).st_mode & S_IFMT == S_IFDIR {
                    try addProfiles(child, under: path)
                } else {
                    try add(child, named: path)
                }
            }
        }

        try addIfPresent("config.json", from: home, as: "config.json")
        try addIfPresent("clashConfig.json", from: home, as: "clashConfig.json")
        let profiles = openat(home, "profiles", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if profiles >= 0 {
            defer { close(profiles) }
            try addProfiles(profiles, under: "profiles")
        } else if errno != ENOENT {
            throw BackupError.invalidSource
        }
        for name in Self.rules {
            try addIfPresent(name, from: rules, as: "customvpn/" + name)
        }

        _ = try Self.validateTree(files: Array(files.keys), directories: [])
        _ = try Self.validateJSON(files)
        return Self.storedZIP(files)
    }

    /// Reads and validates the whole archive. The result contains no profile metadata or payloads.
    public static func inspect(zipAt archive: URL) throws -> Inspection {
        let backup = try readZIP(readArchive(at: archive, limit: maxZIP))
        return Inspection(
            profileFileCount: backup.files.keys.filter { $0.hasPrefix("profiles/") }.count,
            ruleFiles: rules.filter { backup.files["customvpn/" + $0] != nil },
            hasLegacyClashConfig: backup.files["clashConfig.json"] != nil
        )
    }

    /// Publishes a new directory containing home/ and rules/ under an existing, isolated parent.
    /// Full restore preserves the legacy Clash override as home/clashConfig.json when present.
    /// Profiles-only stages a config.json containing just profiles. Applying or merging is up to the caller.
    public static func restore(zipAt archive: URL, to stagingDirectory: URL, option: RecoveryOption) throws {
        try restore(zip: readArchive(at: archive, limit: maxZIP), to: stagingDirectory, option: option)
    }

    static func restore(zip: Data, to stagingDirectory: URL, option: RecoveryOption) throws {
        let backup = try readZIP(zip)
        var files = backup.files
        var directories = backup.directories
        if option == .onlyProfiles {
            files = files.filter { $0.key.hasPrefix("profiles/") }
            guard let config = try? JSONSerialization.data(
                withJSONObject: ["profiles": backup.profiles], options: .withoutEscapingSlashes
            ) else { throw BackupError.invalidConfig }
            guard config.count <= maxFile, files.values.reduce(config.count, { $0 + $1.count }) <= maxExpanded
            else { throw BackupError.limitExceeded }
            files["config.json"] = config
            directories = directories.filter { $0 == "profiles" || $0.hasPrefix("profiles/") }
        }

        func staged(_ path: String) -> String {
            if path == "customvpn" { return "rules" }
            if path.hasPrefix("customvpn/") { return "rules/" + path.dropFirst("customvpn/".count) }
            return "home/" + path
        }

        let (parent, destination) = try openParent(stagingDirectory)
        defer { close(parent) }
        let pending = ".backup-" + UUID().uuidString
        guard mkdirat(parent, pending, 0o700) == 0 else { throw BackupError.fileSystem }
        var published = false
        defer { if !published { unlinkat(parent, pending, AT_REMOVEDIR) } }
        let root = openat(parent, pending, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw BackupError.fileSystem }
        defer { close(root) }
        var createdDirectories: [String] = []
        var createdFiles: [String] = []
        defer {
            if !published {
                for file in createdFiles { unlinkat(root, file, 0) }
                for directory in createdDirectories.reversed() { unlinkat(root, directory, AT_REMOVEDIR) }
            }
        }

        let paths = Set(directories.map(staged)).union(["home", "home/profiles", "rules"])
        // Lexicographic order places a parent before its children.
        for path in paths.sorted() {
            guard mkdirat(root, path, 0o700) == 0 else { throw BackupError.fileSystem }
            createdDirectories.append(path)
        }
        for (path, bytes) in files {
            let file = staged(path)
            let descriptor = openat(root, file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw BackupError.fileSystem }
            createdFiles.append(file)
            defer { close(descriptor) }
            do {
                try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: bytes)
            } catch {
                throw BackupError.fileSystem
            }
        }
        guard renameatx_np(parent, pending, parent, destination, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw BackupError.destinationExists }
            throw BackupError.fileSystem
        }
        published = true
    }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, let path = url.withUnsafeFileSystemRepresentation({ $0.map(String.init(cString:)) }),
              path.hasPrefix("/") else { throw BackupError.invalidSource }
        // macOS keeps these system directories under /private and provides root-level aliases.
        let first = path.split(separator: "/").first
        let physical = first == "var" || first == "tmp" ? "/private" + path : path
        let descriptor = open(physical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw BackupError.invalidSource }
        return descriptor
    }

    private static func openParent(_ url: URL) throws -> (Int32, String) {
        guard url.isFileURL, url.path != "/" else { throw BackupError.unsafePath }
        let name = url.lastPathComponent
        try validateComponent(name)
        return (try openDirectory(url.deletingLastPathComponent()), name)
    }

    private static func fileStatus(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw BackupError.fileSystem }
        return info
    }

    static func readArchive(at archive: URL, limit: Int, prefix: Int? = nil) throws -> Data {
        let (parent, name) = try openParent(archive)
        defer { close(parent) }
        let descriptor = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw BackupError.invalidSource }
        defer { close(descriptor) }
        return try readFile(descriptor, limit: limit, prefix: prefix)
    }

    static func writeArchive(_ data: Data, to archive: URL) throws {
        let (parent, name) = try openParent(archive)
        defer { close(parent) }
        let pending = ".backup-" + UUID().uuidString
        let descriptor = openat(parent, pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BackupError.fileSystem }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard renameat(parent, pending, parent, name) == 0 else { throw BackupError.fileSystem }
        } catch {
            unlinkat(parent, pending, 0)
            throw error
        }
    }

    private static func readFile(_ descriptor: Int32, limit: Int, prefix: Int? = nil) throws -> Data {
        let info = try fileStatus(descriptor)
        guard info.st_mode & S_IFMT == S_IFREG else { throw BackupError.invalidSource }
        guard info.st_size <= limit else { throw BackupError.limitExceeded }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        if let prefix { return try handle.read(upToCount: prefix) ?? Data() }
        var bytes = Data()
        bytes.reserveCapacity(Int(info.st_size))
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: min(64 * 1024, limit - bytes.count + 1))
            } catch {
                throw BackupError.fileSystem
            }
            guard let chunk, !chunk.isEmpty else { return bytes }
            bytes.append(chunk)
            guard bytes.count <= limit else { throw BackupError.limitExceeded }
        }
    }

    private static func validateComponent(_ component: String) throws {
        guard !component.isEmpty, component != ".", component != "..",
              component.utf8.count <= 255,
              !component.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 47 || $0 == 58 || $0 == 92 })
        else { throw BackupError.unsafePath }
    }

    private static func components(_ path: String) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        guard parts.count <= 16, path.utf8.count <= 512 else { throw BackupError.limitExceeded }
        for part in parts { try validateComponent(part) }
        return parts
    }

    private static func validateTree(files: [String], directories: [String]) throws -> [String] {
        var nodes: [String: (name: String, isDirectory: Bool)] = [:]
        let foldLocale = Locale(identifier: "en_US_POSIX")

        func insert(_ path: String, isDirectory: Bool) throws {
            let parts = try components(path)
            switch parts[0] {
            case "config.json", "clashConfig.json":
                guard parts.count == 1, !isDirectory else { throw BackupError.unexpectedEntry }
            case "profiles" where parts.count > 1 || isDirectory:
                break
            case "customvpn" where (parts.count == 1 && isDirectory)
                    || (parts.count == 2 && !isDirectory && rules.contains(parts[1])):
                break
            default:
                throw BackupError.unexpectedEntry
            }

            var prefix = ""
            for (index, part) in parts.enumerated() {
                prefix = prefix.isEmpty ? part : prefix + "/" + part
                let directory = index < parts.count - 1 || isDirectory
                let key = prefix.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: foldLocale)
                if let previous = nodes[key] {
                    guard directory, previous.isDirectory, previous.name.utf8.elementsEqual(prefix.utf8)
                    else { throw BackupError.conflictingEntries }
                } else {
                    guard nodes.count < maxEntries else { throw BackupError.limitExceeded }
                    nodes[key] = (prefix, directory)
                }
            }
        }

        for path in directories { try insert(path, isDirectory: true) }
        for path in files { try insert(path, isDirectory: false) }
        return nodes.values.filter(\.isDirectory).map(\.name)
    }

    private static func validateJSON(_ files: [String: Data]) throws -> [[String: Any]] {
        func object(_ bytes: Data) -> [String: Any]? {
            guard !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { return nil }
            return (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
        }
        guard let config = files["config.json"].flatMap(object) else { throw BackupError.invalidConfig }
        let catalog = config["profiles"]
        guard let profiles = (catalog is NSNull ? [] : catalog ?? []) as? [[String: Any]]
        else { throw BackupError.invalidConfig }
        for profile in profiles {
            guard let id = profile["id"] as? String else { throw BackupError.invalidConfig }
            try validateComponent(id)
        }
        if let legacy = files["clashConfig.json"], object(legacy) == nil { throw BackupError.invalidConfig }
        for name in rules {
            if let data = files["customvpn/" + name], object(data) == nil { throw BackupError.invalidRules }
        }
        return profiles
    }
}

private extension NativeBackup {
    // CustomVPN uses single-disk ZIP32 with stored or raw DEFLATE data.
    static let localSignature = 0x04034b50
    static let centralSignature = 0x02014b50
    static let endSignature = 0x06054b50
    static let utf8Flag = 0x0800

    struct Contents {
        let files: [String: Data]
        let directories: [String]
        let profiles: [[String: Any]]
    }

    struct ZIPEntry {
        let path: String
        let isDirectory: Bool
        let method: Int
        let checksum: Int
        let size: Int
        let localRecord: Range<Int>
        let payload: Range<Int>
    }

    static func readZIP(_ zip: Data) throws -> Contents {
        guard zip.count <= maxZIP else { throw BackupError.limitExceeded }
        guard zip.count >= 22,
              let end = stride(from: zip.count - 22, through: max(0, zip.count - 22 - 65_535), by: -1)
                .first(where: { zip.u32($0) == endSignature && $0 + 22 + zip.u16($0 + 20) == zip.count })
        else { throw BackupError.invalidZIP }

        let count = zip.u16(end + 10)
        let centralOffset = zip.u32(end + 16)
        guard zip.u32(end + 4) == 0, zip.u16(end + 8) == count,
              centralOffset + zip.u32(end + 12) == end else { throw BackupError.unsupportedZIP }
        guard count <= maxEntries else { throw BackupError.limitExceeded }

        var cursor = centralOffset
        var entries: [ZIPEntry] = []
        var paths = Set<String>()
        var expanded = 0
        for _ in 0..<count {
            guard cursor + 46 <= end, zip.u32(cursor) == centralSignature else { throw BackupError.invalidZIP }
            let flags = zip.u16(cursor + 8)
            let method = zip.u16(cursor + 10)
            guard flags & ~(utf8Flag | 0x0006) == 0, method == 0 || method == 8,
                  zip.u16(cursor + 34) == 0 else { throw BackupError.unsupportedZIP }
            let checksum = zip.u32(cursor + 16)
            let compressed = zip.u32(cursor + 20)
            let size = zip.u32(cursor + 24)
            let nameLength = zip.u16(cursor + 28)
            let extraLength = zip.u16(cursor + 30)
            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLength
            let extraEnd = nameEnd + extraLength
            let next = extraEnd + zip.u16(cursor + 32)
            guard next <= end else { throw BackupError.invalidZIP }
            guard size <= maxFile, size <= maxExpanded - expanded else { throw BackupError.limitExceeded }
            expanded += size

            let attributes = zip.u32(cursor + 38)
            let nameBytes = zip[nameStart..<nameEnd]
            guard let name = String(bytes: nameBytes, encoding: .utf8) else { throw BackupError.unsafePath }
            let directory = name.hasSuffix("/")
            let fileType = (attributes >> 16) & Int(S_IFMT)
            guard fileType == 0 || fileType == (directory ? Int(S_IFDIR) : Int(S_IFREG)),
                  attributes & 0x0400 == 0,
                  attributes & 0x10 == 0 || directory else { throw BackupError.unsafePath }
            guard !directory || size == 0 else { throw BackupError.invalidZIP }
            let path = directory ? String(name.dropLast()) : name
            _ = try components(path)
            guard paths.insert(path).inserted else { throw BackupError.conflictingEntries }
            try checkExtras(zip, nameEnd..<extraEnd)

            let local = zip.u32(cursor + 42)
            guard local + 30 <= centralOffset, zip.u32(local) == localSignature,
                  zip.u16(local + 6) == flags, zip.u16(local + 8) == method,
                  zip.u32(local + 14) == checksum, zip.u32(local + 18) == compressed,
                  zip.u32(local + 22) == size, zip.u16(local + 26) == nameLength
            else { throw BackupError.invalidZIP }
            let localNameStart = local + 30
            let localNameEnd = localNameStart + nameLength
            let dataStart = localNameEnd + zip.u16(local + 28)
            let dataEnd = dataStart + compressed
            guard dataEnd <= centralOffset, nameBytes.elementsEqual(zip[localNameStart..<localNameEnd]),
                  method != 0 || compressed == size else { throw BackupError.invalidZIP }
            try checkExtras(zip, localNameEnd..<dataStart)
            entries.append(ZIPEntry(
                path: path, isDirectory: directory, method: method, checksum: checksum, size: size,
                localRecord: local..<dataEnd, payload: dataStart..<dataEnd
            ))
            cursor = next
        }
        guard cursor == end else { throw BackupError.invalidZIP }
        // Every local record must be accounted for exactly once.
        var nextLocal = 0
        for entry in entries.sorted(by: { $0.localRecord.lowerBound < $1.localRecord.lowerBound }) {
            guard entry.localRecord.lowerBound == nextLocal else { throw BackupError.invalidZIP }
            nextLocal = entry.localRecord.upperBound
        }
        guard nextLocal == centralOffset else { throw BackupError.invalidZIP }

        let directories = try validateTree(
            files: entries.filter { !$0.isDirectory }.map(\.path),
            directories: entries.filter(\.isDirectory).map(\.path)
        )
        var files: [String: Data] = [:]
        for entry in entries {
            let bytes = try unpack(zip, entry)
            if !entry.isDirectory { files[entry.path] = bytes }
        }
        return try Contents(files: files, directories: directories, profiles: validateJSON(files))
    }

    static func checkExtras(_ zip: Data, _ range: Range<Int>) throws {
        var offset = range.lowerBound
        while offset < range.upperBound {
            guard offset + 4 <= range.upperBound else { throw BackupError.invalidZIP }
            let kind = zip.u16(offset)
            // Timestamp and Unix user/group fields cannot override paths or file types.
            guard kind == 0x5455 || kind == 0x7875 else { throw BackupError.unsupportedZIP }
            offset += 4 + zip.u16(offset + 2)
            guard offset <= range.upperBound else { throw BackupError.invalidZIP }
        }
    }

    static func unpack(_ zip: Data, _ entry: ZIPEntry) throws -> Data {
        let bytes: Data
        if entry.method == 0 {
            bytes = zip.subdata(in: entry.payload)
        } else {
            var stream = z_stream()
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else { throw BackupError.invalidZIP }
            defer { inflateEnd(&stream) }
            let capacity = entry.size + 1
            var inflated = Data(count: capacity)
            let result = zip.withUnsafeBytes { input in
                inflated.withUnsafeMutableBytes { output in
                    stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress?
                        .advanced(by: entry.payload.lowerBound))
                    stream.avail_in = UInt32(entry.payload.count)
                    stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = UInt32(capacity)
                    return inflate(&stream, Z_FINISH)
                }
            }
            guard result == Z_STREAM_END, stream.avail_in == 0, stream.total_out == entry.size
            else { throw BackupError.invalidZIP }
            inflated.count = entry.size
            bytes = inflated
        }
        guard checksum(bytes) == entry.checksum else { throw BackupError.invalidZIP }
        return bytes
    }

    static func checksum(_ bytes: Data) -> Int {
        bytes.withUnsafeBytes { Int(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))) }
    }

    static func storedZIP(_ files: [String: Data]) -> Data {
        var zip = Data()
        var central = Data()
        let dosDate = 33 // 1980-01-01
        for (path, bytes) in files.sorted(by: { $0.key < $1.key }) {
            let name = Data(path.utf8)
            let offset = zip.count
            var fields = Data()
            fields.append16(20, utf8Flag, 0, 0, dosDate)
            fields.append32(checksum(bytes), bytes.count, bytes.count)
            fields.append16(name.count, 0)

            zip.append32(localSignature)
            zip.append(fields)
            zip.append(name)
            zip.append(bytes)

            central.append32(centralSignature)
            central.append16(0x0314)
            central.append(fields)
            central.append16(0, 0, 0)
            central.append32(0x8180_0000, offset)
            central.append(name)
        }
        let centralOffset = zip.count
        zip.append(central)
        zip.append32(endSignature)
        zip.append16(0, 0, files.count, files.count)
        zip.append32(central.count, centralOffset)
        zip.append16(0)
        return zip
    }
}

private extension Data {
    func u16(_ offset: Int) -> Int {
        Int(self[offset]) | (Int(self[offset + 1]) << 8)
    }

    func u32(_ offset: Int) -> Int {
        u16(offset) | (u16(offset + 2) << 16)
    }

    mutating func append16(_ values: Int...) {
        for value in values {
            Swift.withUnsafeBytes(of: UInt16(value).littleEndian) { append(contentsOf: $0) }
        }
    }

    mutating func append32(_ values: Int...) {
        for value in values {
            Swift.withUnsafeBytes(of: UInt32(value).littleEndian) { append(contentsOf: $0) }
        }
    }
}
