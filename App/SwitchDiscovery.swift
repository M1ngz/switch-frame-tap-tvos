import Darwin
import Foundation
import SFTCore

struct DiscoveredSwitch: Identifiable, Hashable, Sendable {
    var id: String { "\(ip):\(port)" }
    let ip: String
    let port: UInt16
    let label: String
    let viaBeacon: Bool
    var lastSeen: Date
}

/// Dual LAN discovery for Switch Frame Tap:
/// 1. Passive UDP port 9951 beacon listener (`SFTAP1 <ip> <port>`) — works whenever LAN broadcast is permitted.
/// 2. Active `/24` unicast TCP `:9950` scanner — reliable fallback on free-signed tvOS apps without multicast entitlement.
@MainActor
final class SwitchDiscovery: ObservableObject {
    @Published private(set) var devices: [DiscoveredSwitch] = []
    @Published private(set) var isScanningSubnet = false
    @Published private(set) var lastKnownHostOnline = false
    @Published private(set) var localIPv4: String?

    private let beaconLock = NSLock()
    private nonisolated(unsafe) var beaconStopFlag = false
    private nonisolated(unsafe) var beaconSock: Int32 = -1
    private var beaconThread: Thread?

    func startBeaconListener() {
        guard beaconThread == nil else { return }
        beaconLock.lock()
        beaconStopFlag = false
        beaconLock.unlock()

        localIPv4 = Self.detectLocalIPv4()

        let thread = Thread { [weak self] in
            self?.runBeaconLoop()
        }
        thread.name = "sft-beacon"
        beaconThread = thread
        thread.start()
    }

    func stopBeaconListener() {
        beaconLock.lock()
        beaconStopFlag = true
        let sock = beaconSock
        beaconSock = -1
        beaconLock.unlock()

        if sock >= 0 {
            _ = Darwin.shutdown(sock, SHUT_RDWR)
            _ = Darwin.close(sock)
        }
        beaconThread?.cancel()
        beaconThread = nil
    }

    func probeHost(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SftProtocol.isValidIPv4(trimmed) else {
            lastKnownHostOnline = false
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reachable = Self.probeTcpPort(ip: trimmed, port: SftProtocol.defaultTcpPort, timeoutMs: 350)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastKnownHostOnline = reachable
                if reachable {
                    self.upsertDevice(
                        DiscoveredSwitch(
                            ip: trimmed,
                            port: SftProtocol.defaultTcpPort,
                            label: "Switch Frame Tap",
                            viaBeacon: false,
                            lastSeen: Date()
                        )
                    )
                }
            }
        }
    }

    func scanLocalSubnet() {
        guard !isScanningSubnet else { return }
        localIPv4 = Self.detectLocalIPv4()
        guard let myIP = localIPv4 else { return }
        let parts = myIP.split(separator: ".")
        guard parts.count == 4 else { return }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])."
        let myHostOctet = Int(parts[3]) ?? -1

        isScanningSubnet = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 32
            let resultsLock = NSLock()
            var foundIPs: [String] = []

            for host in 1...254 where host != myHostOctet {
                let ip = prefix + String(host)
                queue.addOperation {
                    if Self.probeTcpPort(ip: ip, port: SftProtocol.defaultTcpPort, timeoutMs: 280) {
                        resultsLock.lock()
                        foundIPs.append(ip)
                        resultsLock.unlock()
                    }
                }
            }

            queue.waitUntilAllOperationsAreFinished()

            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                let foundSet = Set(foundIPs)
                self.devices.removeAll { !$0.viaBeacon && !foundSet.contains($0.ip) }
                for ip in foundIPs.sorted() {
                    self.upsertDevice(
                        DiscoveredSwitch(
                            ip: ip,
                            port: SftProtocol.defaultTcpPort,
                            label: "Switch Frame Tap (局域网扫描)",
                            viaBeacon: false,
                            lastSeen: now
                        )
                    )
                }
                self.isScanningSubnet = false
            }
        }
    }

    private func upsertDevice(_ entry: DiscoveredSwitch) {
        if let idx = devices.firstIndex(where: { $0.ip == entry.ip && $0.port == entry.port }) {
            devices[idx] = DiscoveredSwitch(
                ip: entry.ip,
                port: entry.port,
                label: entry.viaBeacon ? entry.label : devices[idx].label,
                viaBeacon: entry.viaBeacon || devices[idx].viaBeacon,
                lastSeen: entry.lastSeen
            )
        } else {
            devices.append(entry)
        }
    }

    private nonisolated func isBeaconStopped() -> Bool {
        beaconLock.lock()
        let stopped = beaconStopFlag
        beaconLock.unlock()
        return stopped || Thread.current.isCancelled
    }

    private nonisolated func runBeaconLoop() {
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return }

        var yes: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 0, tv_usec: 400_000)
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = SftProtocol.defaultBeaconPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(sock)
            return
        }

        beaconLock.lock()
        if beaconStopFlag {
            beaconLock.unlock()
            Darwin.close(sock)
            return
        }
        beaconSock = sock
        beaconLock.unlock()

        var buffer = [UInt8](repeating: 0, count: 512)
        while !isBeaconStopped() {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(sock, &buffer, buffer.count, 0, saPtr, &senderLen)
                }
            }

            if n < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    continue
                }
                break
            }
            if n == 0 { continue }

            let msg = String(decoding: buffer[0..<n], as: UTF8.self)
            guard let beacon = SftProtocol.parseBeacon(msg),
                  beacon.port == SftProtocol.defaultTcpPort else {
                continue
            }

            // Trust the packet's sender IPv4 address over any advertised IP inside payload.
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = sender.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let senderIP = String(cString: ipBuf)
            let entry = DiscoveredSwitch(
                ip: senderIP,
                port: beacon.port,
                label: beacon.label,
                viaBeacon: true,
                lastSeen: Date()
            )
            Task { @MainActor [weak self] in
                guard let self, !self.isBeaconStopped() else { return }
                self.upsertDevice(entry)
            }
        }

        beaconLock.lock()
        let shouldClose = (beaconSock == sock)
        if shouldClose {
            beaconSock = -1
        }
        beaconLock.unlock()
        if shouldClose {
            Darwin.close(sock)
        }
    }

    private nonisolated static func probeTcpPort(ip: String, port: UInt16, timeoutMs: Int32) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return false
        }

        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }

        var yes: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 {
            return true
        }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, timeoutMs) > 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
        return soError == 0
    }

    private nonisolated static func detectLocalIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback,
               let sa = current.pointee.ifa_addr,
               sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" || name == "en1" {
                        return ip
                    }
                    if fallback == nil {
                        fallback = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }
}
