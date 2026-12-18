import Foundation
import XCTest
@testable import NativeCore

final class NativeWebDAVTests: XCTestCase {
    func testUsesLegacyCollectionAndAlwaysRequiresHTTPS() throws {
        let dav = NativeWebDAV(uri: "https://example.test/dav/users/user/", user: "user", password: "fixture", fileName: "my backup.zip")
        XCTAssertEqual(try dav.fileURL.absoluteString, "https://example.test/dav/users/user/CustomVPN/my%20backup.zip")
        XCTAssertEqual(NativeWebDAV().fileName, "backup.cvpn")
        XCTAssertThrowsError(try NativeWebDAV(uri: "http://example.test/dav/", user: "user", password: "fixture").validate())
        XCTAssertThrowsError(try NativeWebDAV(uri: "http://example.test/dav/").validate())
        XCTAssertThrowsError(try NativeWebDAV(uri: "https://example.test", fileName: "../backup.zip").validate())
    }

    func testEncryptedUploadAndReadAtLegacyWebDAVPath() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DAVFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let dav = NativeWebDAV(uri: "https://example.test/files/", fileName: "backup.zip")
        do {
            try await dav.save(Data("plaintext".utf8), session: session)
            XCTFail("Accepted an unencrypted WebDAV upload")
        } catch NativeBackupEnvelope.Failure.unsupported {}
        try await dav.save(DAVFixture.encrypted, session: session)
        let restored = try await dav.load(session: session)
        XCTAssertEqual(restored, DAVFixture.encrypted)
        XCTAssertTrue(NativeProfileTransfer.requiresPassword(for: restored))
        let legacy = NativeWebDAV(uri: "https://example.test/files/", fileName: "old.zip")
        let zip = try await legacy.load(session: session)
        XCTAssertFalse(NativeProfileTransfer.requiresPassword(for: zip))
        do {
            _ = try await NativeWebDAV(uri: "https://example.test/files/").load(session: session)
            XCTFail("Accepted plaintext from a .cvpn URL")
        } catch NativeBackupEnvelope.Failure.unsupported {}
    }
}

private final class DAVFixture: URLProtocol {
    static let encrypted = Data(base64Encoded: "Q1ZQTgEAAQIDBAUGBwgJCgsMDQ4PAAECAwQFBgcICQoLfuOZ4Ksv0HCxgqStr+MzB4zNFpY0wJY=")!

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let status: Int
        var body = Data()
        switch (request.httpMethod, request.url?.absoluteString) {
        case ("MKCOL", "https://example.test/files/CustomVPN/"):
            status = 405
        case ("PUT", "https://example.test/files/CustomVPN/backup.zip"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            let payload = request.httpBody ?? request.httpBodyStream.flatMap { stream -> Data? in
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 128)
                let count = stream.read(&buffer, maxLength: buffer.count)
                return count > 0 ? Data(buffer.prefix(count)) : nil
            }
            XCTAssertEqual(payload, Self.encrypted)
            status = 201
        case ("GET", "https://example.test/files/CustomVPN/backup.zip"):
            status = 200
            body = Self.encrypted
        case ("GET", "https://example.test/files/CustomVPN/old.zip"),
             ("GET", "https://example.test/files/CustomVPN/backup.cvpn"):
            status = 200
            body = Data([0x50, 0x4b, 0x03, 0x04])
        default:
            XCTFail("Unexpected WebDAV request")
            status = 404
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Length": String(body.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
