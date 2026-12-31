import Foundation
import UIKit
import Darwin

/// Battle-tested POSIX BSD IPv4 loopback (`127.0.0.1`) HTTP/1.1 Range server.
/// Avoids iOS Network.framework `NWListener(requiredInterfaceType: .loopback)` connection bugs
/// with out-of-process AVPlayer (`mediaserverd`), binds synchronously in <0.1ms without triggering
/// iOS Local Network Privacy popups, and handles SO_NOSIGPIPE cleanly during rapid AVPlayer seeks.
public final class TurboLocalProxyServer {
    public static let shared = TurboLocalProxyServer()

    private let acceptQueue = DispatchQueue(label: "org.telegram.turboVideo.bsdAccept", qos: .userInitiated)
    private let connQueue = DispatchQueue(label: "org.telegram.turboVideo.bsdConn", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var currentPort: UInt16 = 0
    private let sessionToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var registeredEntries: [String: TurboSparseCacheEntry] = [:]

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.ensureRunning()
        }
    }

    public var listeningPort: UInt16 {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.currentPort
    }

    public func ensureRunning() {
        self.lock.lock()
        let alreadyUp = (self.listenFD >= 0 && self.currentPort != 0 && self.acceptSource != nil)
        self.lock.unlock()
        if alreadyUp {
            return
        }
        self.startSocketListener()
    }

    /// Synchronously guarantees 127.0.0.1 listener is bound and returns the localhost URL for AVPlayer.
    public func registerAndBuildURL(entry: TurboSparseCacheEntry, fileExtension: String = "mp4") -> URL? {
        self.ensureRunning()
        self.lock.lock()
        let port = self.currentPort
        self.lock.unlock()
        guard port != 0 else { return nil }

        let safeID = Data(entry.mediaKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        self.lock.lock()
        self.registeredEntries[safeID] = entry
        self.lock.unlock()

        let ext = fileExtension.isEmpty ? "mp4" : fileExtension
        return URL(string: "http://127.0.0.1:\(port)/s/\(self.sessionToken)/\(safeID).\(ext)")
    }

    public func unregister(mediaKey: String) {
        let safeID = Data(mediaKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        self.lock.lock()
        self.registeredEntries.removeValue(forKey: safeID)
        self.lock.unlock()
    }

    private func startSocketListener() {
        self.lock.lock()
        if let src = self.acceptSource {
            src.cancel()
            self.acceptSource = nil
            self.listenFD = -1
        } else if self.listenFD >= 0 {
            Darwin.close(self.listenFD)
            self.listenFD = -1
        }
        self.currentPort = 0

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            self.lock.unlock()
            return
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0) // ephemeral port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            self.lock.unlock()
            return
        }

        guard Darwin.listen(fd, 128) == 0 else {
            Darwin.close(fd)
            self.lock.unlock()
            return
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            self.lock.unlock()
            return
        }

        let port = UInt16(bigEndian: boundAddr.sin_port)
        self.listenFD = fd
        self.currentPort = port

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(listenFD: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        self.lock.unlock()

        source.resume()
    }

    private func acceptPendingConnections(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &len)
                }
            }
            if clientFD < 0 {
                break
            }
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
            var rcvTimeout = timeval(tv_sec: 15, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
            var sndTimeout = timeval(tv_sec: 30, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

            self.connQueue.async { [weak self] in
                self?.serveClient(fd: clientFD)
            }
        }
    }

    private func resolveEntry(path: String) -> TurboSparseCacheEntry? {
        let prefix = "/s/\(self.sessionToken)/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = String(path.dropFirst(prefix.count))
        let safeID = remainder.components(separatedBy: ".").first ?? remainder
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.registeredEntries[safeID]
    }

    private func serveClient(fd: Int32) {
        defer { Darwin.close(fd) }

        // 1. Read HTTP request headers up to \r\n\r\n
        var headerData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while headerData.count < 32768 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 {
                return
            }
            headerData.append(buf, count: n)
            if headerData.range(of: separator) != nil {
                break
            }
        }
        guard let headerEnd = headerData.range(of: separator),
              let headerText = String(data: headerData.subdata(in: 0 ..< headerEnd.lowerBound), encoding: .utf8) else {
            Self.writeRaw(fd: fd, text: "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).components(separatedBy: "?").first ?? String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            Self.writeRaw(fd: fd, text: "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        guard let entry = self.resolveEntry(path: rawPath) else {
            Self.writeRaw(fd: fd, text: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        let totalSize = entry.totalSize
        guard let (start, end, isPartial) = Self.parseRange(rangeHeader, totalSize: totalSize) else {
            Self.writeRaw(fd: fd, text: "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }

        let contentLength = end - start + 1
        var resp = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        resp += "Content-Type: \(entry.mimeType)\r\n"
        resp += "Accept-Ranges: bytes\r\n"
        resp += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            resp += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        resp += "Connection: close\r\n\r\n"

        guard Self.writeAll(fd: fd, data: Data(resp.utf8)) else {
            return
        }
        if method == "HEAD" {
            return
        }

        entry.beginReader()
        defer { entry.endReader() }

        // 2. Stream requested byte range synchronously in 128 KiB slices for instant first-frame delivery
        var cur = start
        var remaining = contentLength
        let isTinyProbe = contentLength <= 2

        while remaining > 0 {
            let sliceLen = Int(min(remaining, 128 * 1024))
            let sem = DispatchSemaphore(value: 0)
            let resLock = NSLock()
            var sliceResult: Result<Data, Error>?

            let cancelHandle = entry.readSlice(
                offset: cur,
                length: sliceLen,
                scheduleLookahead: !isTinyProbe
            ) { res in
                resLock.lock()
                sliceResult = res
                resLock.unlock()
                sem.signal()
            }

            // Wait up to 35s for chunk while checking periodically if AVPlayer closed the socket
            let deadline = DispatchTime.now() + .seconds(35)
            while sem.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
                if Self.isSocketClosedByPeer(fd: fd) || DispatchTime.now() >= deadline {
                    cancelHandle.cancel()
                    return
                }
            }

            resLock.lock()
            let finalRes = sliceResult
            resLock.unlock()

            guard case let .success(chunk) = finalRes, !chunk.isEmpty else {
                return
            }
            guard Self.writeAll(fd: fd, data: chunk) else {
                return
            }
            cur += Int64(chunk.count)
            remaining -= Int64(chunk.count)
        }
    }

    private static func isSocketClosedByPeer(fd: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 0)
        if rc > 0 {
            if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return true
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                var peekByte: UInt8 = 0
                let n = Darwin.recv(fd, &peekByte, 1, MSG_PEEK | MSG_DONTWAIT)
                if n == 0 {
                    return true
                }
            }
        }
        return false
    }

    private static func writeRaw(fd: Int32, text: String) {
        _ = Self.writeAll(fd: fd, data: Data(text.utf8))
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var sent = 0
            let total = data.count
            while sent < total {
                let n = Darwin.send(fd, base.advanced(by: sent), total - sent, 0)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func parseRange(_ header: String?, totalSize: Int64) -> (Int64, Int64, Bool)? {
        guard let header, !header.isEmpty else {
            return (0, totalSize - 1, false)
        }
        guard header.hasPrefix("bytes=") else { return nil }
        let spec = String(header.dropFirst("bytes=".count)).components(separatedBy: ",").first ?? ""
        let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let left = bounds[0].trimmingCharacters(in: .whitespaces)
        let right = bounds[1].trimmingCharacters(in: .whitespaces)

        if left.isEmpty {
            guard let suffix = Int64(right), suffix > 0 else { return nil }
            let start = max(0, totalSize - suffix)
            return (start, totalSize - 1, true)
        }
        guard let start = Int64(left), start >= 0, start < totalSize else { return nil }
        if right.isEmpty {
            return (start, totalSize - 1, true)
        }
        guard let rawEnd = Int64(right), rawEnd >= start else { return nil }
        return (start, min(totalSize - 1, rawEnd), true)
    }
}
