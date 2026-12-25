//
//  DirectLockdownTransport.swift
//  StosDebug
//
//  A VPN-free way to open a TCP connection to this iPhone's own lockdownd
//  (port 62078), based on the technique documented by zhosix/ldprobe:
//
//    * an AF_INET6 dual-stack socket (`IPV6_V6ONLY = 0`) carries an
//      IPv4-mapped destination (`::ffff:a.b.c.d`);
//    * `IPV6_BOUND_IF = lo0` makes the kernel deliver the connection locally,
//      which is how the sandbox's local port-62078 rule is bypassed;
//    * the destination is this iPhone's own Wi-Fi (`en*`) or Personal Hotspot
//      (`bridge*`) IPv4 address, so lockdownd's iOS 26.4+ peer check sees a
//      real on-link source address instead of a loopback/VPN peer address.
//
//  This file only knows about the socket; see DirectLockdownTunnel.swift for
//  the lockdownd -> heartbeat -> CoreDeviceProxy -> RSD chain that runs over it.
//
//  The socket calls are documented Darwin APIs and this is an independent
//  implementation of the published technique (no code is copied from ldprobe).
//

import Darwin
import Foundation

/// An IPv4 address on this iPhone that lockdownd accepts as a source.
nonisolated struct DirectSourceCandidate: Equatable, CustomStringConvertible {
    /// Interface name, for example `en0` or `bridge100`.
    let interfaceName: String
    /// Its IPv4 address, used as the IPv4-mapped destination.
    let ipv4: String

    var isHotspotBridge: Bool { interfaceName.hasPrefix("bridge") }

    var description: String {
        "\(interfaceName) (\(ipv4))"
    }
}

nonisolated enum DirectSocketError: LocalizedError {
    case socketFailed(Int32)
    case optionFailed(name: String, code: Int32)
    case invalidAddress(String)
    case connectFailed(Int32)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .socketFailed(let code):
            return L10n.format("socket(AF_INET6) failed: %@", Self.describe(code))
        case .optionFailed(let name, let code):
            return L10n.format("setsockopt(%@) failed: %@", name, Self.describe(code))
        case .invalidAddress(let address):
            return L10n.format("could not parse IPv4-mapped IPv6 address %@", address)
        case .connectFailed(let code):
            return L10n.format("connect failed: %@", Self.describe(code))
        case .timedOut:
            return L10n.string("connection timed out")
        }
    }

    private static func describe(_ code: Int32) -> String {
        let message = strerror(code).map { String(cString: $0) } ?? L10n.string("unknown error")
        return L10n.format("%@ (errno %@)", message, String(code))
    }
}

nonisolated enum DirectLockdownTransport {
    /// lockdownd's fixed TCP port.
    static let lockdownPort: UInt16 = 62078

    /// Connecting is delivered over loopback; the destination address still
    /// has to be a real on-link address (see the file comment).
    static let loopbackInterfaceName = "lo0"

    /// How long to wait for a single TCP connect attempt.
    static let defaultConnectTimeout: TimeInterval = 2.5

    // MARK: - Interface discovery

    /// This iPhone's own Wi-Fi/Personal Hotspot IPv4 addresses, Wi-Fi first.
    ///
    /// Only locally deliverable, non-point-to-point addresses qualify:
    /// Wi-Fi (`en*`) and the Personal Hotspot bridge (`bridge*`). Loopback,
    /// link-local, cellular (`pdp*`, point-to-point), tunnels (`utun*`) and
    /// Apple's internal links (`awdl*`, `llw*`, `anpi*`, `ap*`) are excluded —
    /// lockdownd either cannot be reached from them or rejects them as a source.
    static func candidates() -> [DirectSourceCandidate] {
        var result: [DirectSourceCandidate] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let flags = entry.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0,
                  flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }

            let name = String(cString: entry.pointee.ifa_name)
            guard isCandidateInterface(name) else { continue }
            guard let ipv4 = ipv4Address(from: address) else { continue }
            guard !ipv4.hasPrefix("127."), !ipv4.hasPrefix("169.254."), ipv4 != "0.0.0.0" else { continue }

            if !result.contains(where: { $0.interfaceName == name && $0.ipv4 == ipv4 }) {
                result.append(DirectSourceCandidate(interfaceName: name, ipv4: ipv4))
            }
        }

        func rank(_ candidate: DirectSourceCandidate) -> Int {
            if candidate.interfaceName == "en0" { return 0 }
            if candidate.interfaceName.hasPrefix("en") { return 1 }
            return 2
        }

        return result.sorted { lhs, rhs in
            let lhsRank = rank(lhs)
            let rhsRank = rank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            if lhs.interfaceName != rhs.interfaceName { return lhs.interfaceName < rhs.interfaceName }
            return lhs.ipv4 < rhs.ipv4
        }
    }

    /// Whether the interface can source a direct lockdown connection.
    static func isCandidateInterface(_ name: String) -> Bool {
        // `ap*` (the hotspot's AP side) is intentionally excluded: it is not
        // the locally deliverable address lockdownd accepts.
        if name.hasPrefix("ap") { return false }
        return name.hasPrefix("en") || name.hasPrefix("bridge")
    }

    private static func ipv4Address(from address: UnsafePointer<sockaddr>) -> String? {
        guard Int(address.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size else { return nil }
        var storage = sockaddr_in()
        withUnsafeMutableBytes(of: &storage) { destination in
            destination.copyBytes(
                from: UnsafeRawBufferPointer(start: address, count: MemoryLayout<sockaddr_in>.size)
            )
        }
        var raw = storage.sin_addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &raw, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    // MARK: - Socket

    /// Opens a connected socket to `port` on this iPhone, sourced from
    /// `candidate` and delivered over `lo0`. The caller owns the returned file
    /// descriptor. `idevice_from_fd` duplicates it, so the caller must close it
    /// once the FFI has taken its duplicate.
    static func openSocket(
        from candidate: DirectSourceCandidate,
        port: UInt16,
        timeout: TimeInterval = defaultConnectTimeout
    ) throws -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DirectSocketError.socketFailed(errno) }
        var keepOpen = false
        defer { if !keepOpen { close(fd) } }

        // Avoid SIGPIPE if the device hangs up while the FFI writes.
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Dual-stack so the IPv4-mapped destination below is carried as IPv4.
        var v6Only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw DirectSocketError.optionFailed(name: "IPV6_V6ONLY", code: errno)
        }

        // Deliver over loopback: this is what gets past the sandbox rule for
        // local port 62078.
        var loopbackIndex = if_nametoindex(loopbackInterfaceName)
        guard loopbackIndex != 0 else {
            throw DirectSocketError.optionFailed(name: "if_nametoindex(lo0)", code: errno)
        }
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loopbackIndex,
                         socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            throw DirectSocketError.optionFailed(name: "IPV6_BOUND_IF", code: errno)
        }

        var destination = sockaddr_in6()
        destination.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        destination.sin6_family = sa_family_t(AF_INET6)
        destination.sin6_port = port.bigEndian
        let mappedAddress = "::ffff:\(candidate.ipv4)"
        guard mappedAddress.withCString({ inet_pton(AF_INET6, $0, &destination.sin6_addr) }) == 1 else {
            throw DirectSocketError.invalidAddress(mappedAddress)
        }

        let originalFlags = fcntl(fd, F_GETFL, 0)
        guard originalFlags >= 0 else {
            throw DirectSocketError.optionFailed(name: "F_GETFL", code: errno)
        }
        guard fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
            throw DirectSocketError.optionFailed(name: "F_SETFL(O_NONBLOCK)", code: errno)
        }

        let connectResult = withUnsafePointer(to: &destination) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }

        if connectResult != 0 {
            let immediateError = errno
            guard immediateError == EINPROGRESS || immediateError == EWOULDBLOCK else {
                throw DirectSocketError.connectFailed(immediateError)
            }

            let deadline = Date().addingTimeInterval(max(0.05, timeout))
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { throw DirectSocketError.timedOut }
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let polled = poll(&descriptor, 1, Int32(max(1, remaining * 1000)))
                if polled < 0 {
                    if errno == EINTR { continue }
                    throw DirectSocketError.optionFailed(name: "poll", code: errno)
                }
                if polled == 0 { throw DirectSocketError.timedOut }
                break
            }

            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                throw DirectSocketError.optionFailed(name: "SO_ERROR", code: errno)
            }
            guard socketError == 0 else {
                throw DirectSocketError.connectFailed(socketError)
            }
        }

        // Back to blocking: idevice-ffi's Idevice/Tokio wrapper handles its own
        // non-blocking mode on a duplicate of this descriptor.
        guard fcntl(fd, F_SETFL, originalFlags) == 0 else {
            throw DirectSocketError.optionFailed(name: "F_SETFL(blocking)", code: errno)
        }

        keepOpen = true
        return fd
    }

    /// `openSocket` with context for the connection log.
    static func dial(_ candidate: DirectSourceCandidate, port: UInt16) throws -> Int32 {
        do {
            return try openSocket(from: candidate, port: port)
        } catch {
            ConnectionLog.log("Direct socket: \(candidate.interfaceName) -> port \(port) failed: \(error.localizedDescription)")
            throw error
        }
    }
}
