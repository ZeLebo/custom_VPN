import CommonCrypto
import CryptoKit
import Foundation

/// CVPN v1 authenticates the header ("CVPN", version byte, 16-byte salt)
/// followed by the CryptoKit combined box (12-byte nonce, encrypted ZIP, 16-byte tag).
enum NativeBackupEnvelope {
    static let magic = Data("CVPN".utf8)
    private static let version = magic + Data([1])
    static let prefixLength = version.count
    private static let headerLength = version.count + 16
    private static let overhead = headerLength + 12 + 16
    static let maxSize = NativeBackup.maxZIP + overhead

    enum Failure: LocalizedError {
        case weakPassword, unsupported, invalid, keyFailure

        var errorDescription: String? {
            switch self {
            case .weakPassword: return "Пароль резервной копии должен содержать не менее \(NativeProfileTransfer.minimumPasswordLength) символов"
            case .unsupported: return "Формат резервной копии не поддерживается"
            case .invalid: return "Неверный пароль или повреждённая резервная копия"
            case .keyFailure: return "Не удалось создать ключ резервной копии"
            }
        }
    }

    static func seal(_ zip: Data, password: String) throws -> Data {
        guard password.count >= NativeProfileTransfer.minimumPasswordLength,
              !password.allSatisfy(\.isWhitespace) else { throw Failure.weakPassword }
        guard zip.count <= NativeBackup.maxZIP else { throw NativeBackup.BackupError.limitExceeded }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let header = version + salt
        let key = try deriveKey(password, salt: salt)
        let box = try AES.GCM.seal(zip, using: key, authenticating: header)
        guard let combined = box.combined else { throw Failure.keyFailure }
        return header + combined
    }

    static func validatePrefix(_ prefix: Data, allowLegacy: Bool) throws {
        if allowLegacy, prefix.starts(with: [0x50, 0x4b, 0x03, 0x04]) { return }
        guard prefix.starts(with: version) else { throw Failure.unsupported }
    }

    static func validate(_ archive: Data, allowLegacy: Bool = false) throws {
        try validatePrefix(archive, allowLegacy: allowLegacy)
        if archive.starts(with: magic) {
            guard archive.count <= maxSize else { throw NativeBackup.BackupError.limitExceeded }
            guard archive.count > overhead else { throw Failure.invalid }
        } else if archive.count > NativeBackup.maxZIP {
            throw NativeBackup.BackupError.limitExceeded
        }
    }

    static func open(_ archive: Data, password: String?) throws -> Data {
        try validate(archive, allowLegacy: password == nil)
        guard archive.starts(with: magic) else { return Data(archive) }
        guard let password else { throw Failure.invalid }
        let header = archive.prefix(headerLength)
        let key = try deriveKey(password, salt: header.suffix(16))
        do {
            let box = try AES.GCM.SealedBox(combined: archive.dropFirst(headerLength))
            return try AES.GCM.open(box, using: key, authenticating: header)
        } catch {
            throw Failure.invalid
        }
    }

    private static func deriveKey(_ password: String, salt: Data) throws -> SymmetricKey {
        let normalized = password.precomposedStringWithCanonicalMapping
        var derived = Data(count: 32)
        defer { derived.resetBytes(in: 0..<32) }
        let status = derived.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { bytes in
                normalized.withCString { utf8 in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), utf8, normalized.utf8.count,
                                        bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                                        output.bindMemory(to: UInt8.self).baseAddress, output.count)
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.keyFailure }
        return SymmetricKey(data: derived)
    }
}
