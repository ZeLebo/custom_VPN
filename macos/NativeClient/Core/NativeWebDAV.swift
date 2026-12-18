import Foundation

public struct NativeWebDAV: Codable, Sendable {
    public var uri: String
    public var user: String
    public var password: String
    public var fileName: String

    public init(uri: String = "", user: String = "", password: String = "", fileName: String = "backup.cvpn") {
        self.uri = uri
        self.user = user
        self.password = password
        self.fileName = fileName
    }

    var fileURL: URL {
        get throws { try collectionURL.appendingPathComponent(fileName, isDirectory: false) }
    }

    var collectionURL: URL {
        get throws {
            guard let base = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
                  base.scheme?.lowercased() == "https",
                  let url = base.url, base.host?.isEmpty == false, base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
                  !user.contains(":"), !fileName.isEmpty, fileName != ".", fileName != "..",
                  !fileName.contains(where: { $0 == "/" || $0 == "\\" || $0.isNewline }) else { throw Failure.invalidConfiguration }
            return url.appendingPathComponent("CustomVPN", isDirectory: true)
        }
    }

    public func validate() throws { _ = try fileURL }

    public func save(_ archive: Data) async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        try await save(archive, session: session)
    }

    func save(_ archive: Data, session: URLSession) async throws {
        try NativeBackupEnvelope.validate(archive)
        let collection = try await request("MKCOL", url: collectionURL, session: session)
        guard (200..<300).contains(collection) || collection == 405 else { throw Failure.http(collection) }
        let status = try await request("PUT", url: fileURL, session: session, body: archive)
        guard (200..<300).contains(status) else { throw Failure.http(status) }
    }

    public func load() async throws -> Data {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        return try await load(session: session)
    }

    func load(session: URLSession) async throws -> Data {
        let (body, response) = try await session.bytes(for: makeRequest("GET", url: fileURL))
        let status = try Self.status(response)
        guard (200..<300).contains(status) else { throw Failure.http(status) }
        let limit = NativeBackupEnvelope.maxSize
        guard response.expectedContentLength <= limit else { throw Failure.tooLarge }
        var archive = Data()
        if response.expectedContentLength > 0 { archive.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in body {
            guard archive.count < limit else { throw Failure.tooLarge }
            archive.append(byte)
        }
        try NativeBackupEnvelope.validate(archive, allowLegacy: !fileName.lowercased().hasSuffix(".cvpn"))
        return archive
    }

    private func request(_ method: String, url: URL, session: URLSession, body: Data? = nil) async throws -> Int {
        var request = makeRequest(method, url: url)
        if let body {
            request.httpBody = body
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let (_, response) = try await session.bytes(for: request)
        return try Self.status(response)
    }

    private func makeRequest(_ method: String, url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !user.isEmpty || !password.isEmpty {
            request.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: RedirectPolicy(), delegateQueue: nil)
    }

    private static func status(_ response: URLResponse) throws -> Int {
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        return http.statusCode
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private enum Failure: LocalizedError {
        case invalidConfiguration, invalidResponse, http(Int), tooLarge
        var errorDescription: String? {
            switch self {
            case .invalidConfiguration: return "Проверьте адрес WebDAV и имя файла. Для резервных копий требуется HTTPS."
            case .invalidResponse: return "Сервер WebDAV вернул неожиданный ответ"
            case .http(let code): return "Сервер WebDAV вернул HTTP \(code)"
            case .tooLarge: return "Резервная копия WebDAV превышает 72 МиБ"
            }
        }
    }
}
