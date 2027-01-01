//
//  DaemonSocket.swift
//  ProactiveCool
//
//  Shared Unix-domain socket constants, protocol, client, and low-level I/O helpers
//

import Darwin
import Foundation

// MARK: - Target Temperature Limits

nonisolated enum TargetTempLimits {
    /// Minimum configurable target hotspot temperature (°C)
    static let minTempC: Int = 60
    /// Maximum configurable target hotspot temperature (°C)
    static let maxTempC: Int = 85
    /// Default target hotspot temperature (°C)
    static let defaultTempC: Int = 70

    static func clamp(_ tempC: Int) -> Int {
        min(max(tempC, minTempC), maxTempC)
    }

    static func isValid(_ tempC: Int) -> Bool {
        tempC >= minTempC && tempC <= maxTempC
    }
}

// MARK: - Protocol

nonisolated enum DaemonCommand: Sendable, Equatable {
    case max
    case auto
    case target(Int)
    case ping

    var wireValue: String {
        switch self {
        case .max:
            return "max"
        case .auto:
            return "auto"
        case .target(let tempC):
            return "target:\(tempC)"
        case .ping:
            return "ping"
        }
    }

    init?(wireValue: String) {
        switch wireValue {
        case "max":
            self = .max
        case "auto":
            self = .auto
        case "ping":
            self = .ping
        default:
            let prefix = "target:"
            guard wireValue.hasPrefix(prefix),
                  let tempC = Int(wireValue.dropFirst(prefix.count)),
                  TargetTempLimits.isValid(tempC) else {
                return nil
            }
            self = .target(tempC)
        }
    }
}

nonisolated enum DaemonResponse: Sendable, Equatable {
    case ok
    case error(String)

    var wireLine: String {
        switch self {
        case .ok:
            return "ok\n"
        case .error(let reason):
            let sanitized = reason
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            return "err:\(sanitized)\n"
        }
    }

    static func parse(_ line: String) -> DaemonResponse {
        if line == "ok" {
            return .ok
        }
        if line.hasPrefix("err:") {
            return .error(String(line.dropFirst(4)))
        }
        return .error("Unexpected Answer: \(line)")
    }
}

// MARK: - Unix-Domain Socket Helpers

nonisolated enum DaemonSocket {
    /// Socket path owned by root's `/var/run` directory
    static let path = "/var/run/ProactiveCoolDaemon.sock"

    /// Build a `sockaddr_un` for the given filesystem path.
    static func makeSockAddr(path: String = DaemonSocket.path) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else { return nil }

        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            dest.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                dest[index] = byte
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    /// Prevent `SIGPIPE` when writing to a disconnected peer.
    static func configureNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Apply send and receive timeouts to a blocking socket descriptor.
    static func configureTimeouts(_ fd: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
    }

    /// Read a single `\n`-terminated UTF-8 line (trimmed of CR/LF).
    static func readLine(from fd: Int32, maxLength: Int = 256) -> String? {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(64)
        var byte: UInt8 = 0

        while buffer.count < maxLength {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                if byte == UInt8(ascii: "\n") {
                    break
                }
                if byte != UInt8(ascii: "\r") {
                    buffer.append(byte)
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }

        guard !buffer.isEmpty else { return nil }
        return String(bytes: buffer, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Write all UTF-8 bytes of `text` to `fd`.
    @discardableResult
    static func writeAll(_ text: String, to fd: Int32) -> Bool {
        let bytes = Array(text.utf8)
        var sent = 0

        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            while sent < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: sent), bytes.count - sent)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

// MARK: - Socket Client

nonisolated enum DaemonClientError: Error, CustomStringConvertible, Sendable, Equatable {
    case invalidSocketPath
    case daemonUnavailable
    case ioFailed(String)
    case daemonRejected(String)

    var description: String {
        switch self {
        case .invalidSocketPath:
            return "Invalid Socket Path."
        case .daemonUnavailable:
            return "Daemon cannot be reached (check local.ProactiveCoolDaemon)."
        case .ioFailed(let detail):
            return "Socket Error: \(detail)"
        case .daemonRejected(let reason):
            return "Daemon Error: \(reason)"
        }
    }
}

nonisolated enum DaemonClient {
    /// Send a single command to the root daemon and wait for its one-line reply.
    /// Safe to call from a background thread (or synchronously during app termination).
    static func send(
        _ command: DaemonCommand,
        path: String = DaemonSocket.path,
        timeoutSeconds: Int = 3
    ) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DaemonClientError.ioFailed(String(cString: strerror(errno)))
        }
        defer { Darwin.close(fd) }

        DaemonSocket.configureNoSigPipe(fd)
        DaemonSocket.configureTimeouts(fd, seconds: timeoutSeconds)

        guard var addr = DaemonSocket.makeSockAddr(path: path) else {
            throw DaemonClientError.invalidSocketPath
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw DaemonClientError.daemonUnavailable
            }
            throw DaemonClientError.ioFailed(String(cString: strerror(code)))
        }

        guard DaemonSocket.writeAll("\(command.wireValue)\n", to: fd) else {
            throw DaemonClientError.ioFailed("Unable to send command.")
        }

        guard let reply = DaemonSocket.readLine(from: fd) else {
            throw DaemonClientError.ioFailed("No answer from daemon.")
        }

        switch DaemonResponse.parse(reply) {
        case .ok:
            return
        case .error(let reason):
            throw DaemonClientError.daemonRejected(reason)
        }
    }
}
