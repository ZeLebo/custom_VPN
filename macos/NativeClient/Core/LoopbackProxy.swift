import Darwin
import Foundation

enum LoopbackProxy {
    static func freePort() throws -> UInt16 {
        let descriptor = try streamSocket()
        defer { Darwin.close(descriptor) }
        var address = loopback(port: 0)
        let result = withAddress(&address) { Darwin.bind(descriptor, $0, $1) }
        guard result == 0 else { throw Failure.unavailable }
        let read = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                return Darwin.getsockname(descriptor, socketAddress, &length)
            }
        }
        guard read == 0 else { throw Failure.unavailable }
        return UInt16(bigEndian: address.sin_port)
    }

    static func confirmsSOCKS(port: UInt16) -> Bool {
        guard let descriptor = try? streamSocket() else { return false }
        defer { Darwin.close(descriptor) }
        var address = loopback(port: port)
        guard withAddress(&address, { Darwin.connect(descriptor, $0, $1) }) == 0 else { return false }
        let greeting: [UInt8] = [5, 1, 0]
        guard Darwin.send(descriptor, greeting, greeting.count, 0) == greeting.count else { return false }
        var answer: [UInt8] = [0, 0]
        let count = Darwin.recv(descriptor, &answer, answer.count, MSG_WAITALL)
        return count == 2 && answer == [5, 0]
    }

    private static func streamSocket() throws -> Int32 {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw Failure.unavailable }
        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        guard Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              Darwin.setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              Darwin.setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              Darwin.setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            Darwin.close(descriptor)
            throw Failure.unavailable
        }
        return descriptor
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return address
    }

    private static func withAddress<Result>(_ address: inout sockaddr_in, _ work: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                work($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { "Не удалось выделить локальный сокет Mihomo" }
    }
}
