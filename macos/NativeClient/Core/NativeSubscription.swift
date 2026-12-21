import CryptoKit
import Darwin
import Foundation
import IOKit

public enum NativeSubscription {
    public struct DownloadResult: Sendable {
        public let data: Data
        public let hwidNotSupported: Bool
        public let hwidLimitReached: Bool
    }

    public static func download(_ address: String, userAgent: String? = nil, sendDeviceHeaders: Bool = false) async throws -> Data {
        try await downloadDetailed(address, userAgent: userAgent, sendDeviceHeaders: sendDeviceHeaders).data
    }

    public static func downloadDetailed(_ address: String, userAgent: String? = nil, sendDeviceHeaders: Bool = false) async throws -> DownloadResult {
        guard let components = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let url = components.url, components.host != nil, components.user == nil, components.password == nil else {
            throw Failure.invalidURL
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 35
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: RedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = makeRequest(url, userAgent: userAgent, sendDeviceHeaders: sendDeviceHeaders)
        let limit = 16 * 1024 * 1024
        do {
            let (response, metadata) = try await session.bytes(for: request)
            guard let http = metadata as? HTTPURLResponse else { throw Failure.unavailable }
            guard 200..<300 ~= http.statusCode else { throw Failure.httpStatus(http.statusCode) }
            guard metadata.expectedContentLength <= limit else { throw Failure.tooLarge }
            var data = Data()
            if metadata.expectedContentLength > 0 { data.reserveCapacity(Int(metadata.expectedContentLength)) }
            for try await byte in response {
                guard data.count < limit else { throw Failure.tooLarge }
                data.append(byte)
            }
            guard !data.isEmpty else { throw Failure.empty }
            let hwidNotSupported = http.value(forHTTPHeaderField: "x-hwid-not-supported")?.lowercased() == "true"
            let hwidLimitReached = http.value(forHTTPHeaderField: "x-hwid-max-devices-reached")?.lowercased() == "true"
            return DownloadResult(data: data, hwidNotSupported: hwidNotSupported, hwidLimitReached: hwidLimitReached)
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }

    static func makeRequest(_ url: URL, userAgent: String?, sendDeviceHeaders: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        // Some panels match only the start of the UA and otherwise return Base64 URI lists.
        let custom = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = custom.flatMap { $0.isEmpty ? nil : $0 } ?? "Clash.Meta CustomVPN/0.8"
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        if sendDeviceHeaders, url.scheme?.lowercased() == "https" {
            for (name, value) in deviceHeaders { request.setValue(value, forHTTPHeaderField: name) }
        }
        return request
    }

    static func compactDeviceID(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02X", $0) }.joined()
    }

    private static let deviceHeaders: [String: String] = {
        var headers = ["x-device-os": "macOS", "x-ver-os": ProcessInfo.processInfo.operatingSystemVersionString]
        var size = 0
        if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 {
            var model = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.model", &model, &size, nil, 0) == 0 {
                headers["x-device-model"] = String(cString: model)
            }
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }
            if let uuid = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !uuid.isEmpty {
                headers["x-hwid"] = compactDeviceID(uuid)
            }
        }
        return headers
    }()

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let source = response.url, let destination = request.url else { completionHandler(nil); return }
            guard source.scheme != "https" || destination.scheme == "https" else { completionHandler(nil); return }
            if destination.host == source.host, (destination.port ?? 443) == (source.port ?? 443) {
                completionHandler(request)
            } else {
                var redirected = request
                for header in ["x-hwid", "x-device-os", "x-ver-os", "x-device-model"] {
                    redirected.setValue(nil, forHTTPHeaderField: header)
                }
                completionHandler(redirected)
            }
        }
    }

    private enum Failure: LocalizedError {
        case invalidURL, unavailable, httpStatus(Int), tooLarge, empty
        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Введите HTTP- или HTTPS-адрес подписки"
            case .unavailable: return "Не удалось скачать подписку"
            case .httpStatus(let status): return "Сервер подписки вернул HTTP \(status)"
            case .tooLarge: return "Подписка превышает 16 МиБ"
            case .empty: return "Сервер вернул пустую подписку"
            }
        }
    }
}
