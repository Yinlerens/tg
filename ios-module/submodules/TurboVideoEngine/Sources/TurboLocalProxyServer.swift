import Foundation
import UIKit
import Network

/// Zero-dependency Apple Network.framework (`NWListener`) loopback HTTP/1.1 Range server on 127.0.0.1.
/// Replaces fragile AVAssetResourceLoaderDelegate with rock-solid RFC 7233 206 Partial Content streaming
/// and automatically recovers across iOS background/foreground/PiP lifecycle transitions.
public final class TurboLocalProxyServer {
    public static let shared = TurboLocalProxyServer()

    private let queue = DispatchQueue(label: "org.telegram.turboVideo.localProxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var currentPort: UInt16 = 0
    private let sessionToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var registeredEntries: [String: TurboSparseCacheEntry] = [:]
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.ensureRunning()
        }
    }

    public func ensureRunning() {
        self.lock.lock()
        let alreadyReady = (self.listener != nil && self.currentPort != 0)
        self.lock.unlock()
        if alreadyReady {
            return
        }
        self.startListener()
    }

    /// Registers a cache entry and returns the localhost URL ready for AVPlayer / KSPlayer.
    public func registerAndBuildURL(entry: TurboSparseCacheEntry, fileExtension: String = "mp4") -> URL? {
        self.ensureRunning()

        // Wait briefly (up to 400ms) for ephemeral port assignment on very first cold call
        let deadline = CFAbsoluteTimeGetCurrent() + 0.4
        var port: UInt16 = 0
        while CFAbsoluteTimeGetCurrent() < deadline {
            self.lock.lock()
            port = self.currentPort
            self.lock.unlock()
            if port != 0 { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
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

    private func startListener() {
        self.lock.lock()
        self.listener?.cancel()
        self.listener = nil
        self.currentPort = 0
        self.lock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = .loopback
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        guard let nwListener = try? NWListener(using: params, on: .any) else {
            return
        }

        nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
            guard let self, let nwListener else { return }
            switch state {
            case .ready:
                if let port = nwListener.port?.rawValue {
                    self.lock.lock()
                    self.currentPort = port
                    self.lock.unlock()
                }
            case .failed, .cancelled:
                self.lock.lock()
                if self.listener === nwListener {
                    self.listener = nil
                    self.currentPort = 0
                }
                self.lock.unlock()
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self] conn in
            self?.handleNewConnection(conn)
        }

        self.lock.lock()
        self.listener = nwListener
        self.lock.unlock()

        nwListener.start(queue: self.queue)
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        self.lock.lock()
        self.activeConnections[id] = connection
        self.lock.unlock()

        let session = ProxyConnectionSession(connection: connection, server: self) { [weak self] in
            self?.lock.lock()
            self?.activeConnections.removeValue(forKey: id)
            self?.lock.unlock()
        }
        session.start(on: self.queue)
    }

    fileprivate func resolveEntry(path: String) -> TurboSparseCacheEntry? {
        // Expected path: /s/<sessionToken>/<safeID>.<ext>
        let prefix = "/s/\(self.sessionToken)/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = String(path.dropFirst(prefix.count))
        let safeID = remainder.components(separatedBy: ".").first ?? remainder
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.registeredEntries[safeID]
    }
}

private final class ProxyConnectionSession {
    private let connection: NWConnection
    private unowned let server: TurboLocalProxyServer
    private let onClosed: () -> Void
    private var requestBuffer = Data()
    private var activeReadCancel: TurboCancellable?
    private var activeEntry: TurboSparseCacheEntry?
    private var closed = false
    private let lock = NSLock()

    init(connection: NWConnection, server: TurboLocalProxyServer, onClosed: @escaping () -> Void) {
        self.connection = connection
        self.server = server
        self.onClosed = onClosed
    }

    func start(on queue: DispatchQueue) {
        self.connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        self.connection.start(queue: queue)
        self.receiveHeader()
    }

    private func receiveHeader() {
        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                _ = error
                self.close()
                return
            }
            if let data {
                self.requestBuffer.append(data)
            }
            if let headerEnd = self.requestBuffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = self.requestBuffer.subdata(in: 0 ..< headerEnd.lowerBound)
                self.handleHTTPRequest(headerData: headerData)
                return
            }
            if isComplete || self.requestBuffer.count > 32768 {
                self.close()
                return
            }
            self.receiveHeader()
        }
    }

    private func handleHTTPRequest(headerData: Data) {
        guard let text = String(data: headerData, encoding: .utf8) else {
            self.sendError(400, "Bad Request")
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            self.sendError(400, "Bad Request")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            self.sendError(400, "Bad Request")
            return
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).components(separatedBy: "?").first ?? String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            self.sendError(405, "Method Not Allowed")
            return
        }
        guard let entry = self.server.resolveEntry(path: rawPath) else {
            self.sendError(404, "Not Found")
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        let totalSize = entry.totalSize
        guard let (start, end, isPartial) = Self.parseRange(rangeHeader, totalSize: totalSize) else {
            self.sendError(416, "Range Not Satisfiable", extraHeaders: "Content-Range: bytes */\(totalSize)\r\n")
            return
        }

        let contentLength = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(entry.mimeType)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        self.lock.lock()
        self.activeEntry = entry
        self.lock.unlock()
        entry.beginReader()

        self.connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil || method == "HEAD" {
                self.close()
                return
            }
            self.streamBytes(entry: entry, current: start, remaining: contentLength)
        })
    }

    private func streamBytes(entry: TurboSparseCacheEntry, current: Int64, remaining: Int64) {
        self.lock.lock()
        let isClosed = self.closed
        self.lock.unlock()
        if isClosed || remaining <= 0 {
            self.close()
            return
        }

        // Stream in 256 KiB slices for low first-byte latency and smooth AVPlayer ingestion
        let sliceSize = Int(min(remaining, 256 * 1024))
        let cancel = entry.readSlice(offset: current, length: sliceSize, scheduleLookahead: true) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(chunk):
                if chunk.isEmpty {
                    self.close()
                    return
                }
                let nextOffset = current + Int64(chunk.count)
                let nextRemaining = remaining - Int64(chunk.count)
                self.connection.send(content: chunk, completion: .contentProcessed { [weak self] sendErr in
                    guard let self else { return }
                    if sendErr != nil || nextRemaining <= 0 {
                        self.close()
                        return
                    }
                    self.streamBytes(entry: entry, current: nextOffset, remaining: nextRemaining)
                })
            case .failure:
                self.close()
            }
        }

        self.lock.lock()
        self.activeReadCancel = cancel
        self.lock.unlock()
    }

    private func sendError(_ code: Int, _ reason: String, extraHeaders: String = "") {
        let resp = "HTTP/1.1 \(code) \(reason)\r\n\(extraHeaders)Content-Length: 0\r\nConnection: close\r\n\r\n"
        self.connection.send(content: Data(resp.utf8), completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    private func close() {
        self.lock.lock()
        if self.closed {
            self.lock.unlock()
            return
        }
        self.closed = true
        let cancel = self.activeReadCancel
        self.activeReadCancel = nil
        let entry = self.activeEntry
        self.activeEntry = nil
        self.lock.unlock()

        cancel?.cancel()
        entry?.endReader()
        self.connection.cancel()
        self.onClosed()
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
