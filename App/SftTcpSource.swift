import Darwin
import Foundation
import SFTCore

enum SftTcpError: Error, CustomStringConvertible {
    case invalidAddress
    case connectionRefused(String)
    case connectTimedOut(String)
    case connectFailed(String, Int32)
    case readFailed(Int32)

    var description: String {
        switch self {
        case .invalidAddress:
            return "IPv4 地址无效"
        case .connectionRefused(let host):
            return "\(host) 在线但未开启网络串流（请在 Switch 端的 Switch Frame Tap 中把 Connection 设为 Network 并重启）"
        case .connectTimedOut(let host):
            return "连接 \(host):9950 超时，请确认 Switch Lite 与 Apple TV 在同一局域网"
        case .connectFailed(let host, let code):
            return "连接 \(host) 失败（errno \(code): \(String(cString: strerror(code)))）"
        case .readFailed(let code):
            return "网络读取失败（errno \(code): \(String(cString: strerror(code)))）"
        }
    }
}

/// Low-latency POSIX TCP socket transport for SFTR v2 (`SftByteSource`).
final class SftTcpSource: SftByteSource {
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32 = -1
    private var isClosed = false

    func connect(host: String, port: UInt16 = SftProtocol.defaultTcpPort, timeoutMs: Int32 = 900) throws {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        let converted = host.withCString { cHost in
            inet_pton(AF_INET, cHost, &addr.sin_addr)
        }
        guard converted == 1 else {
            throw SftTcpError.invalidAddress
        }

        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw SftTcpError.connectFailed(host, errno)
        }

        var closedEarly = false
        defer {
            if closedEarly {
                Darwin.close(sock)
            }
        }

        var yes: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_KEEPALIVE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        var keepIdle: Int32 = 3
        var keepInterval: Int32 = 1
        var keepCount: Int32 = 3
        _ = setsockopt(sock, IPPROTO_TCP, TCP_KEEPALIVE, &keepIdle, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, IPPROTO_TCP, TCP_KEEPINTVL, &keepInterval, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, IPPROTO_TCP, TCP_KEEPCNT, &keepCount, socklen_t(MemoryLayout<Int32>.size))

        // Set non-blocking for bounded connect timeout
        let origFlags = fcntl(sock, F_GETFL, 0)
        if origFlags >= 0 {
            _ = fcntl(sock, F_SETFL, origFlags | O_NONBLOCK)
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectRes < 0 {
            let err = errno
            if err != EINPROGRESS {
                closedEarly = true
                if err == ECONNREFUSED {
                    throw SftTcpError.connectionRefused(host)
                }
                throw SftTcpError.connectFailed(host, err)
            }

            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
            if pollRes == 0 {
                closedEarly = true
                throw SftTcpError.connectTimedOut(host)
            }
            if pollRes < 0 {
                let pErr = errno
                closedEarly = true
                throw SftTcpError.connectFailed(host, pErr)
            }

            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            if soError != 0 {
                closedEarly = true
                if soError == ECONNREFUSED {
                    throw SftTcpError.connectionRefused(host)
                }
                throw SftTcpError.connectFailed(host, soError)
            }
        }

        // Restore blocking mode and apply 250ms SO_RCVTIMEO so readPacket can check cancellation cleanly
        if origFlags >= 0 {
            _ = fcntl(sock, F_SETFL, origFlags)
        }
        var rcvTimeout = timeval(tv_sec: 0, tv_usec: 250_000)
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))

        var rcvBuf: Int32 = 512 * 1024
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            closedEarly = true
            throw SftProtocolError.stopped
        }
        fd = sock
        stateLock.unlock()
    }

    func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int {
        stateLock.lock()
        let sock = fd
        let closed = isClosed
        stateLock.unlock()

        guard !closed, sock >= 0 else { return -1 }

        let n = Darwin.recv(sock, buffer, maxLength, 0)
        if n > 0 {
            return n
        }
        if n == 0 {
            return -1
        }
        let err = errno
        if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
            return 0
        }
        if err == EBADF || err == ECONNRESET || err == ENOTCONN {
            return -1
        }
        throw SftTcpError.readFailed(err)
    }

    @discardableResult
    func request(_ message: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }

        stateLock.lock()
        let sock = fd
        let closed = isClosed
        stateLock.unlock()

        guard !closed, sock >= 0 else { return false }

        return message.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return false }
            var sent = 0
            while sent < message.count {
                let n = Darwin.send(sock, base.advanced(by: sent), message.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR {
                        continue
                    }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    func close() {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return
        }
        isClosed = true
        let sock = fd
        fd = -1
        stateLock.unlock()

        if sock >= 0 {
            _ = Darwin.shutdown(sock, SHUT_RDWR)
            _ = Darwin.close(sock)
        }
    }

    deinit {
        close()
    }
}
