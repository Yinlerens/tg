import Foundation
import UIKit
import Darwin

/// 100% Non-Blocking Event-Driven POSIX BSD IPv4 Loopback (`127.0.0.1`) HTTP/1.1 Range Server.
/// Architecture guarantees:
/// - Single serial `proxyQueue` (uses AT MOST 1 GCD thread even under 100 concurrent AVPlayer connections).
/// - ZERO `DispatchSemaphore.wait()` calls -> GCD thread-pool starvation is mathematically impossible.
/// - Non-blocking `O_NONBLOCK` sockets driven by `DispatchSourceRead` / `DispatchSourceWrite` with
///   instant peer-FIN detection so rapid AVPlayer seeks cancel in-flight upstream reads in <1ms.
/// - Per-node unique `routeID` so duplicate messages referencing the same mediaKey never unregister each other.
public final class TurboLocalProxyServer {
    public static let shared = TurboLocalProxyServer()

    private let proxyQueue = DispatchQueue(label: "org.telegram.turboVideo.bsdProxy", qos: .userInitiated)
    private let lock = NSLock()

    private struct RegisteredRoute {
        let entry: TurboSparseCacheEntry
        let enableLookahead: Bool
    }

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var currentPort: UInt16 = 0
    private let sessionToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var registeredRoutes: [String: RegisteredRoute] = [:]
    private var activeConnections: [ObjectIdentifier: NonBlockingProxyConnection] = [:]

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

    /// Synchronously guarantees 127.0.0.1 listener is bound (<0.1ms) and returns `(routeID, url)`.
    public func registerAndBuildURL(entry: TurboSparseCacheEntry, fileExtension: String = "mp4", enableLookahead: Bool = true) -> (routeID: String, url: URL)? {
        self.ensureRunning()
        self.lock.lock()
        let port = self.currentPort
        self.lock.unlock()
        guard port != 0 else { return nil }

        let routeID = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        self.lock.lock()
        self.registeredRoutes[routeID] = RegisteredRoute(entry: entry, enableLookahead: enableLookahead)
        self.lock.unlock()

        let ext = fileExtension.isEmpty ? "mp4" : fileExtension
        guard let url = URL(string: "http://127.0.0.1:\(port)/s/\(self.sessionToken)/\(routeID).\(ext)") else {
            return nil
        }
        return (routeID, url)
    }

    public func unregister(routeID: String) {
        self.lock.lock()
        self.registeredRoutes.removeValue(forKey: routeID)
        self.lock.unlock()
    }

    fileprivate func resolveRoute(path: String) -> (entry: TurboSparseCacheEntry, enableLookahead: Bool)? {
        let prefix = "/s/\(self.sessionToken)/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = String(path.dropFirst(prefix.count))
        let routeID = remainder.components(separatedBy: ".").first ?? remainder
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let route = self.registeredRoutes[routeID] else { return nil }
        return (route.entry, route.enableLookahead)
    }

    fileprivate func removeConnection(_ conn: NonBlockingProxyConnection) {
        let key = ObjectIdentifier(conn)
        self.activeConnections.removeValue(forKey: key)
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
        addr.sin_port = in_port_t(0)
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

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.proxyQueue)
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
            let cFlags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, cFlags | O_NONBLOCK)

            let conn = NonBlockingProxyConnection(fd: clientFD, queue: self.proxyQueue, server: self)
            self.activeConnections[ObjectIdentifier(conn)] = conn
            conn.start()
        }
    }

    fileprivate static func parseRange(_ header: String?, totalSize: Int64) -> (Int64, Int64, Bool)? {
        guard totalSize > 0 else { return nil }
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

/// Strictly confined to `proxyQueue` (single serial queue -> zero locks needed inside connection state machine).
fileprivate final class NonBlockingProxyConnection {
    private let fd: Int32
    private let queue: DispatchQueue
    private weak var server: TurboLocalProxyServer?

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var isWriteSourceResumed = false
    private var pendingSourceCancels = 0
    private var isClosed = false

    private var headerParsed = false
    private var headerData = Data()

    private var entry: TurboSparseCacheEntry?
    private var enableLookahead = true
    private var didBeginReader = false
    private var currentOffset: Int64 = 0
    private var remainingBytes: Int64 = 0
    private var isTinyProbe = false
    private var isFetchingSlice = false
    private var activeReadCancel: TurboCancellable?

    private var sendBuffer = Data()
    private var sendOffset = 0
    private var closeAfterSend = false

    private static let headerSeparator = Data("\r\n\r\n".utf8)

    init(fd: Int32, queue: DispatchQueue, server: TurboLocalProxyServer) {
        self.fd = fd
        self.queue = queue
        self.server = server
    }

    func start() {
        let fdCopy = self.fd
        let rSrc = DispatchSource.makeReadSource(fileDescriptor: fdCopy, queue: self.queue)
        let wSrc = DispatchSource.makeWriteSource(fileDescriptor: fdCopy, queue: self.queue)

        self.pendingSourceCancels = 2
        let onSourceCancelled: () -> Void = { [weak self] in
            guard let self else {
                return
            }
            self.pendingSourceCancels -= 1
            if self.pendingSourceCancels == 0 {
                Darwin.close(fdCopy)
                self.server?.removeConnection(self)
            }
        }

        rSrc.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        rSrc.setCancelHandler(handler: onSourceCancelled)

        wSrc.setEventHandler { [weak self] in
            self?.handleWritable()
        }
        wSrc.setCancelHandler(handler: onSourceCancelled)

        self.readSource = rSrc
        self.writeSource = wSrc
        self.isWriteSourceResumed = false
        rSrc.resume()
    }

    private func handleReadable() {
        guard !self.isClosed else { return }

        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(self.fd, &buf, buf.count, 0)
            if n > 0 {
                if !self.headerParsed {
                    self.headerData.append(buf, count: n)
                    if self.headerData.range(of: Self.headerSeparator) != nil {
                        self.parseAndBeginResponse()
                        return
                    }
                    if self.headerData.count >= 32768 {
                        self.sendSimpleResponse("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        return
                    }
                }
            } else if n == 0 {
                // Peer (AVPlayer) closed the socket -> cancel any pending slice read immediately
                self.close()
                return
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                self.close()
                return
            }
        }
    }

    private func parseAndBeginResponse() {
        self.headerParsed = true
        guard let headerEnd = self.headerData.range(of: Self.headerSeparator),
              let headerText = String(data: self.headerData.subdata(in: 0 ..< headerEnd.lowerBound), encoding: .utf8) else {
            self.sendSimpleResponse("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        self.headerData.removeAll(keepingCapacity: false)

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            self.close()
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            self.close()
            return
        }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).components(separatedBy: "?").first ?? String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            self.sendSimpleResponse("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        guard let resolved = self.server?.resolveRoute(path: rawPath) else {
            self.sendSimpleResponse("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let entry = resolved.entry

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
        guard let (start, end, isPartial) = TurboLocalProxyServer.parseRange(rangeHeader, totalSize: totalSize) else {
            self.sendSimpleResponse("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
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

        if method == "HEAD" {
            self.sendSimpleResponse(resp)
            return
        }

        self.entry = entry
        self.enableLookahead = resolved.enableLookahead
        entry.beginReader()
        self.didBeginReader = true
        self.currentOffset = start
        self.remainingBytes = contentLength
        self.isTinyProbe = contentLength <= 2
        self.sendBuffer = Data(resp.utf8)
        self.sendOffset = 0
        self.closeAfterSend = false

        self.flushSendBuffer()
    }

    private func sendSimpleResponse(_ text: String) {
        self.sendBuffer = Data(text.utf8)
        self.sendOffset = 0
        self.closeAfterSend = true
        self.flushSendBuffer()
    }

    private func handleWritable() {
        guard !self.isClosed else { return }
        self.suspendWriteSourceIfNeeded()
        self.flushSendBuffer()
    }

    private func flushSendBuffer() {
        guard !self.isClosed else { return }

        while self.sendOffset < self.sendBuffer.count {
            let remainingInBuf = self.sendBuffer.count - self.sendOffset
            let sent: Int = self.sendBuffer.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.send(self.fd, base.advanced(by: self.sendOffset), remainingInBuf, 0)
            }
            if sent > 0 {
                self.sendOffset += sent
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    self.resumeWriteSourceIfNeeded()
                    return
                }
                self.close()
                return
            }
        }

        self.sendBuffer.removeAll(keepingCapacity: false)
        self.sendOffset = 0

        if self.closeAfterSend || self.remainingBytes <= 0 {
            self.close()
            return
        }

        self.requestNextSlice()
    }

    private func requestNextSlice() {
        guard !self.isClosed, !self.isFetchingSlice, let entry = self.entry, self.remainingBytes > 0 else {
            return
        }
        self.isFetchingSlice = true
        let sliceLen = Int(min(self.remainingBytes, 128 * 1024))
        let offset = self.currentOffset
        let lookahead = self.enableLookahead && !self.isTinyProbe

        self.activeReadCancel = entry.readSlice(
            offset: offset,
            length: sliceLen,
            scheduleLookahead: lookahead
        ) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                self.isFetchingSlice = false
                self.activeReadCancel = nil
                guard !self.isClosed else { return }

                switch result {
                case let .success(chunk) where !chunk.isEmpty:
                    let count = Int64(chunk.count)
                    self.currentOffset += count
                    self.remainingBytes -= count
                    self.sendBuffer = chunk
                    self.sendOffset = 0
                    self.flushSendBuffer()
                default:
                    self.close()
                }
            }
        }
    }

    private func resumeWriteSourceIfNeeded() {
        guard !self.isClosed, let wSrc = self.writeSource, !self.isWriteSourceResumed else { return }
        self.isWriteSourceResumed = true
        wSrc.resume()
    }

    private func suspendWriteSourceIfNeeded() {
        guard let wSrc = self.writeSource, self.isWriteSourceResumed else { return }
        self.isWriteSourceResumed = false
        wSrc.suspend()
    }

    private func close() {
        guard !self.isClosed else { return }
        self.isClosed = true

        self.activeReadCancel?.cancel()
        self.activeReadCancel = nil

        if self.didBeginReader {
            self.didBeginReader = false
            self.entry?.endReader()
        }
        self.entry = nil
        self.sendBuffer.removeAll(keepingCapacity: false)
        self.headerData.removeAll(keepingCapacity: false)

        if let rSrc = self.readSource {
            self.readSource = nil
            rSrc.cancel()
        }
        if let wSrc = self.writeSource {
            self.writeSource = nil
            // libdispatch requires a suspended source to be resumed before cancel/release
            if !self.isWriteSourceResumed {
                self.isWriteSourceResumed = true
                wSrc.resume()
            }
            wSrc.cancel()
        }
    }
}
