import Foundation
import Postbox
import TelegramCore
import SwiftSignalKit

/// Extracted cloud metadata for a Telegram video file, including strict secret-chat classification.
public struct TurboMediaDescriptor {
    public let mediaKey: String
    public let dcId: Int?
    public let docId: Int64?
    public let accessHash: Int64?
    public let fileReferenceData: Data?
    public let totalSize: Int64
    public let mimeType: String
    public let fileName: String
    public let duration: Double
    public let videoCodec: String?
    public let isSecretOrPrivate: Bool
    public let fileReference: FileMediaReference
    public let userLocation: MediaResourceUserLocation

    public static func from(
        fileReference: FileMediaReference,
        userLocation: MediaResourceUserLocation
    ) -> TurboMediaDescriptor? {
        let media = fileReference.media
        guard let size = media.size, size > 0 else {
            return nil
        }

        // Ironclad Privacy Guard: Secret chats, secret media, or self-destructing media NEVER touch VPS.
        var isSecret = false
        if media.resource is SecretFileMediaResource {
            isSecret = true
        }
        if case let .message(msgRef, _) = fileReference {
            if msgRef.isSecret == true {
                isSecret = true
            }
            if let peerId = msgRef.id?.peerId, peerId.namespace == Namespaces.Peer.SecretChat {
                isSecret = true
            }
        }

        var codec: String?
        for attr in media.attributes {
            if case let .Video(_, _, _, _, _, videoCodec) = attr {
                codec = videoCodec
                break
            }
        }

        var dcId: Int?
        var docId: Int64?
        var accessHash: Int64?
        var fileRefBytes: Data?
        var key = "res:\(media.resource.id.stringRepresentation)"

        if let cloud = media.resource as? CloudDocumentMediaResource {
            dcId = cloud.datacenterId
            docId = cloud.fileId
            accessHash = cloud.accessHash
            fileRefBytes = cloud.fileReference
            key = "doc:\(cloud.datacenterId):\(cloud.fileId)"
        }

        let mime = media.mimeType.isEmpty ? "video/mp4" : media.mimeType
        let name = media.fileName ?? "tg_\(media.fileId.id).mp4"

        return TurboMediaDescriptor(
            mediaKey: key,
            dcId: dcId,
            docId: docId,
            accessHash: accessHash,
            fileReferenceData: fileRefBytes,
            totalSize: size,
            mimeType: mime,
            fileName: name,
            duration: media.duration ?? 0.0,
            videoCodec: codec,
            isSecretOrPrivate: isSecret,
            fileReference: fileReference,
            userLocation: userLocation
        )
    }
}

/// Shared URLSession tuned for parallel HTTP/3 (QUIC) + HTTP/2 Range streaming against Korea VPS.
public final class TurboEdgeHTTPClient {
    public static let shared = TurboEdgeHTTPClient()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.timeoutIntervalForRequest = 20.0
        cfg.timeoutIntervalForResource = 120.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.waitsForConnectivity = false
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        self.session = URLSession(configuration: cfg)
    }

    public func makeStreamURL(descriptor: TurboMediaDescriptor, baseURL: String) -> URL? {
        guard let dc = descriptor.dcId,
              let doc = descriptor.docId,
              let hash = descriptor.accessHash else {
            return nil
        }
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard var comps = URLComponents(string: "\(trimmed)/api/v1/stream/doc/\(dc)/\(doc)") else {
            return nil
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "access_hash", value: String(hash)),
            URLQueryItem(name: "size", value: String(descriptor.totalSize)),
            URLQueryItem(name: "mime", value: descriptor.mimeType),
            URLQueryItem(name: "name", value: descriptor.fileName),
        ]
        if let ref = descriptor.fileReferenceData, !ref.isEmpty {
            let b64url = ref.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            items.append(URLQueryItem(name: "file_ref", value: b64url))
        }
        comps.queryItems = items
        return comps.url
    }

    public func fetchRange(
        url: URL,
        token: String,
        offset: Int64,
        length: Int,
        timeout: TimeInterval,
        isHighPriority: Bool = true,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> TurboCancellable {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        if #available(iOS 15.0, *) {
            req.assumesHTTP3Capable = true
        }

        let task = self.session.dataTask(with: req) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(NSError(domain: "TurboEdge", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response"])))
                return
            }
            guard (200 ... 299).contains(http.statusCode), let data else {
                completion(.failure(NSError(domain: "TurboEdge", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Edge HTTP \(http.statusCode)"])))
                return
            }
            completion(.success(data))
        }
        task.priority = isHighPriority ? URLSessionTask.highPriority : URLSessionTask.lowPriority
        task.resume()
        return TurboClosureCancellable {
            task.cancel()
        }
    }

    public func postJSON(path: String, payload: [String: Any], completion: ((Bool) -> Void)? = nil) {
        let cfg = TurboVideoConfigStore.shared.current
        let token = TurboVideoConfigStore.shared.edgeAuthToken
        guard cfg.enableKoreaVPS, !cfg.edgeServerBaseURL.isEmpty, !token.isEmpty else {
            completion?(false)
            return
        }
        let trimmed = cfg.edgeServerBaseURL.hasSuffix("/") ? String(cfg.edgeServerBaseURL.dropLast()) : cfg.edgeServerBaseURL
        guard let url = URL(string: trimmed + path),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            completion?(false)
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if #available(iOS 15.0, *) {
            req.assumesHTTP3Capable = true
        }
        let task = self.session.dataTask(with: req) { _, resp, err in
            let ok = err == nil && ((resp as? HTTPURLResponse).map { (200 ... 299).contains($0.statusCode) } ?? false)
            completion?(ok)
        }
        task.resume()
    }

    public func probeHealth(baseURL: String, token: String, completion: @escaping (Result<(rttMs: Int, statusText: String), Error>) -> Void) {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: trimmed + "/api/v1/status") else {
            completion(.failure(NSError(domain: "TurboEdge", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])))
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let start = CFAbsoluteTimeGetCurrent()
        self.session.dataTask(with: req) { data, resp, err in
            let rtt = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            if let err {
                completion(.failure(err))
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                completion(.failure(NSError(domain: "TurboEdge", code: -2)))
                return
            }
            guard http.statusCode == 200, let data else {
                completion(.failure(NSError(domain: "TurboEdge", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])))
                return
            }
            var summary = "OK"
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tg = obj["telegram"] as? [String: Any] {
                let authed = (tg["authenticated"] as? Bool) ?? false
                let user = (tg["user_display"] as? String) ?? ""
                summary = authed ? "TG Connected (\(user))" : "Server OK (needs VPS login)"
            }
            completion(.success((rtt, summary)))
        }.resume()
    }
}

/// Phase 3 Local MTProto High-Priority Upstream directly backed by Postbox.MediaBox + fetchedMediaResource(.maximum).
public final class TurboLocalMTProtoUpstream: TurboChunkUpstream {
    private let postbox: Postbox
    private let descriptor: TurboMediaDescriptor
    private let routeTag: TurboDataRoute

    public init(postbox: Postbox, descriptor: TurboMediaDescriptor) {
        self.postbox = postbox
        self.descriptor = descriptor
        self.routeTag = descriptor.isSecretOrPrivate ? .secretDirect : .localMTProto
    }

    public func fetchChunk(
        offset: Int64,
        length: Int,
        isHighPriority: Bool,
        completion: @escaping (Result<(Data, TurboDataRoute), Error>) -> Void
    ) -> TurboCancellable {
        let end = min(self.descriptor.totalSize, offset + Int64(length))
        guard end > offset else {
            completion(.success((Data(), self.routeTag)))
            return TurboClosureCancellable {}
        }
        let range: Range<Int64> = offset ..< end
        let resource = self.descriptor.fileReference.media.resource
        let resRef = self.descriptor.fileReference.resourceReference(resource)

        let priority: MediaBoxFetchPriority = isHighPriority ? .maximum : .elevated
        let fetchDisp = fetchedMediaResource(
            mediaBox: self.postbox.mediaBox,
            userLocation: self.descriptor.userLocation,
            userContentType: .video,
            reference: resRef,
            ranges: [(range, priority)],
            statsCategory: .generic
        ).start()

        let dataDisp = (self.postbox.mediaBox.resourceData(
            resource,
            size: self.descriptor.totalSize,
            in: range,
            mode: .complete
        ) |> take(1)).start(next: { [routeTag = self.routeTag] data, _ in
            fetchDisp.dispose()
            completion(.success((data, routeTag)))
        }, error: { _ in
            fetchDisp.dispose()
            completion(.failure(NSError(domain: "TurboMTProto", code: -1, userInfo: [NSLocalizedDescriptionKey: "MediaBox range read error"])))
        })

        return TurboClosureCancellable {
            fetchDisp.dispose()
            dataDisp.dispose()
        }
    }

    public func cancelActiveLocalFetch() {
        let resource = self.descriptor.fileReference.media.resource
        self.postbox.mediaBox.cancelInteractiveResourceFetch(resource)
    }

    public func notifySeekPreempt(byteOffset: Int64) {
        let resource = self.descriptor.fileReference.media.resource
        self.postbox.mediaBox.cancelInteractiveResourceFetch(resource)
        guard byteOffset >= 0 else { return }
        let end = min(self.descriptor.totalSize, byteOffset + 4 * 1024 * 1024)
        guard end > byteOffset else { return }
        let resRef = self.descriptor.fileReference.resourceReference(resource)
        _ = fetchedMediaResource(
            mediaBox: self.postbox.mediaBox,
            userLocation: self.descriptor.userLocation,
            userContentType: .video,
            reference: resRef,
            ranges: [(byteOffset ..< end, .maximum)],
            statsCategory: .generic
        ).start()
    }
}

/// Circuit-breaking hybrid upstream:
/// 1. Secret chats -> ALWAYS local MTProto (zero bytes sent to VPS).
/// 2. Cloud chats -> Korea VPS Edge HTTP/3+HTTP/2 parallel Range with fast circuit-breaker failover to local MTProto!
public final class TurboHybridUpstream: TurboChunkUpstream {
    private let descriptor: TurboMediaDescriptor
    private let localFallback: TurboLocalMTProtoUpstream
    private let lock = NSLock()
    private var consecutiveFailures: Int = 0
    private var circuitOpenUntil: CFAbsoluteTime = 0

    public init(postbox: Postbox, descriptor: TurboMediaDescriptor) {
        self.descriptor = descriptor
        self.localFallback = TurboLocalMTProtoUpstream(postbox: postbox, descriptor: descriptor)
    }

    private func shouldUseKoreaVPS() -> (url: URL, token: String, timeout: TimeInterval)? {
        // Hard privacy invariant: never route secret chats to any external server
        if self.descriptor.isSecretOrPrivate {
            return nil
        }
        let cfg = TurboVideoConfigStore.shared.current
        let token = TurboVideoConfigStore.shared.edgeAuthToken
        guard cfg.enableKoreaVPS, !cfg.edgeServerBaseURL.isEmpty, !token.isEmpty else {
            return nil
        }
        self.lock.lock()
        let circuitOpen = CFAbsoluteTimeGetCurrent() < self.circuitOpenUntil
        self.lock.unlock()
        if circuitOpen {
            return nil
        }
        guard let url = TurboEdgeHTTPClient.shared.makeStreamURL(descriptor: self.descriptor, baseURL: cfg.edgeServerBaseURL) else {
            return nil
        }
        return (url, token, max(8.0, cfg.vpsConnectTimeoutSeconds * 6.0))
    }

    public func fetchChunk(
        offset: Int64,
        length: Int,
        isHighPriority: Bool,
        completion: @escaping (Result<(Data, TurboDataRoute), Error>) -> Void
    ) -> TurboCancellable {
        guard let edge = self.shouldUseKoreaVPS() else {
            return self.localFallback.fetchChunk(offset: offset, length: length, isHighPriority: isHighPriority, completion: completion)
        }

        let boxLock = NSLock()
        var activeCancel: TurboCancellable?
        var cancelled = false

        activeCancel = TurboEdgeHTTPClient.shared.fetchRange(
            url: edge.url,
            token: edge.token,
            offset: offset,
            length: length,
            timeout: edge.timeout,
            isHighPriority: isHighPriority
        ) { [weak self] result in
            guard let self else { return }
            boxLock.lock()
            let wasCancelled = cancelled
            boxLock.unlock()
            if wasCancelled { return }

            switch result {
            case let .success(data):
                self.lock.lock()
                self.consecutiveFailures = 0
                self.lock.unlock()
                completion(.success((data, .koreaVPS)))
            case let .failure(err):
                let nsErr = err as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    completion(.failure(err))
                    return
                }
                self.recordEdgeFailure()
                // Only fail over to local MTProto for foreground demand reads; background prefetch drops cleanly
                guard isHighPriority else {
                    completion(.failure(err))
                    return
                }
                let fallbackCancel = self.localFallback.fetchChunk(offset: offset, length: length, isHighPriority: true, completion: completion)
                boxLock.lock()
                if cancelled {
                    fallbackCancel.cancel()
                } else {
                    activeCancel = fallbackCancel
                }
                boxLock.unlock()
            }
        }

        return TurboClosureCancellable {
            boxLock.lock()
            cancelled = true
            let c = activeCancel
            activeCancel = nil
            boxLock.unlock()
            c?.cancel()
        }
    }

    public func notifySeekPreempt(byteOffset: Int64) {
        if self.shouldUseKoreaVPS() != nil, let dc = self.descriptor.dcId, let doc = self.descriptor.docId {
            TurboEdgeHTTPClient.shared.postJSON(
                path: "/api/v1/seek",
                payload: [
                    "media_key": self.descriptor.mediaKey,
                    "dc_id": dc,
                    "doc_id": doc,
                    "byte_offset": byteOffset,
                ]
            )
        } else if byteOffset >= 0 {
            self.localFallback.notifySeekPreempt(byteOffset: byteOffset)
        } else {
            self.localFallback.cancelActiveLocalFetch()
        }
    }

    private func recordEdgeFailure() {
        self.lock.lock()
        self.consecutiveFailures += 1
        if self.consecutiveFailures >= 4 {
            self.circuitOpenUntil = CFAbsoluteTimeGetCurrent() + 12.0
        }
        self.lock.unlock()
    }
}
