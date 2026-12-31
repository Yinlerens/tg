import Foundation
import UIKit
import Darwin
import CryptoKit
import RangeSet
import SwiftSignalKit

public protocol TurboChunkUpstream: AnyObject {
    func fetchChunk(offset: Int64, length: Int, isHighPriority: Bool, completion: @escaping (Result<(Data, TurboDataRoute), Error>) -> Void) -> TurboCancellable
    func notifySeekPreempt(byteOffset: Int64)
}

public protocol TurboCancellable: AnyObject {
    func cancel()
}

public final class TurboClosureCancellable: TurboCancellable {
    private let lock = NSLock()
    private var action: (() -> Void)?

    public init(_ action: @escaping () -> Void) {
        self.action = action
    }

    public func cancel() {
        self.lock.lock()
        let fn = self.action
        self.action = nil
        self.lock.unlock()
        fn?()
    }
}

/// MP4 top-level box layout inspection (detects tail-moov files that stall cold startup).
public enum TurboMP4Layout: String, Codable {
    case unknown
    case fastStart
    case tailMoov
    case nonMP4

    public static func inspect(prefix: Data) -> TurboMP4Layout {
        guard prefix.count >= 12 else { return .unknown }
        return prefix.withUnsafeBytes { raw -> TurboMP4Layout in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return .unknown
            }
            let firstType = Self.fourCC(ptr + 4)
            if firstType != "ftyp" {
                return .nonMP4
            }
            var offset = 0
            let limit = prefix.count
            while offset + 8 <= limit {
                let size32 = UInt32(ptr[offset]) << 24 |
                    UInt32(ptr[offset + 1]) << 16 |
                    UInt32(ptr[offset + 2]) << 8 |
                    UInt32(ptr[offset + 3])
                let kind = Self.fourCC(ptr + offset + 4)
                var boxSize: UInt64 = UInt64(size32)
                if size32 == 1 {
                    guard offset + 16 <= limit else { break }
                    var hi: UInt64 = 0
                    for i in 0 ..< 8 {
                        hi = (hi << 8) | UInt64(ptr[offset + 8 + i])
                    }
                    boxSize = hi
                } else if size32 == 0 {
                    if kind == "moov" { return .fastStart }
                    if kind == "mdat" { return .tailMoov }
                    break
                }
                if boxSize < 8 { break }
                if kind == "moov" { return .fastStart }
                if kind == "mdat" { return .tailMoov }
                if boxSize > UInt64(limit - offset) { break }
                offset += Int(boxSize)
            }
            return .unknown
        }
    }

    private static func fourCC(_ p: UnsafePointer<UInt8>) -> String {
        let bytes = [p[0], p[1], p[2], p[3]]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }
}

/// L1 in-memory hot chunk cache (LRU, memory-warning aware).
final class TurboRAMSlab {
    private final class Node {
        let key: String
        var data: Data
        var prev: Node?
        var next: Node?
        init(key: String, data: Data) {
            self.key = key
            self.data = data
        }
    }

    private let lock = NSLock()
    private var maxBytes: Int
    private var currentBytes: Int = 0
    private var map: [String: Node] = [:]
    private var head: Node?
    private var tail: Node?

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.purgeAll()
        }
    }

    func updateLimit(maxBytes: Int) {
        self.lock.lock()
        self.maxBytes = maxBytes
        self.evictIfNeededLocked()
        self.lock.unlock()
    }

    func get(_ key: String) -> Data? {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let node = self.map[key] else { return nil }
        self.moveToFrontLocked(node)
        return node.data
    }

    func put(_ key: String, data: Data) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.maxBytes > 0, data.count <= self.maxBytes else { return }
        if let existing = self.map[key] {
            self.currentBytes -= existing.data.count
            existing.data = data
            self.currentBytes += data.count
            self.moveToFrontLocked(existing)
        } else {
            let node = Node(key: key, data: data)
            self.map[key] = node
            self.insertFrontLocked(node)
            self.currentBytes += data.count
        }
        self.evictIfNeededLocked()
    }

    func purgeAll() {
        self.lock.lock()
        self.map.removeAll()
        self.head = nil
        self.tail = nil
        self.currentBytes = 0
        self.lock.unlock()
    }

    private func insertFrontLocked(_ node: Node) {
        node.prev = nil
        node.next = self.head
        self.head?.prev = node
        self.head = node
        if self.tail == nil {
            self.tail = node
        }
    }

    private func moveToFrontLocked(_ node: Node) {
        guard self.head !== node else { return }
        node.prev?.next = node.next
        node.next?.prev = node.prev
        if self.tail === node {
            self.tail = node.prev
        }
        self.insertFrontLocked(node)
    }

    private func evictIfNeededLocked() {
        while self.currentBytes > self.maxBytes, let last = self.tail {
            self.map.removeValue(forKey: last.key)
            self.currentBytes -= last.data.count
            self.tail = last.prev
            self.tail?.next = nil
            if self.head === last {
                self.head = nil
            }
            last.prev = nil
            last.next = nil
        }
    }
}

private struct TurboEntryMetadata: Codable {
    var key: String
    var totalSize: Int64
    var chunkSize: Int
    var mimeType: String
    var layout: TurboMP4Layout
    var bitmapBase64: String
    var lastAccessUnix: Int64
}

/// Manages L1 RAM slab + L2 large sparse disk cache (10–50 GB LRU) on iOS.
/// Guarantee: `entry(...)` performs ZERO filesystem I/O on the calling thread (<0.01ms on Main Thread).
public final class TurboSparseCacheManager {
    public static let shared = TurboSparseCacheManager()

    public static let defaultChunkSize = 512 * 1024 // 512 KiB aligned with Korea VPS & Telegram MTProto

    private let rootURL: URL
    private let lock = NSLock()
    private var entries: [String: TurboSparseCacheEntry] = [:]
    let ramSlab: TurboRAMSlab
    /// Single serial NVMe disk queue: eliminates GCD thread explosion while saturating iPhone flash (>1 GB/s).
    let diskQueue = DispatchQueue(label: "org.telegram.turboVideo.sparseDisk", qos: .userInitiated)

    private init() {
        let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.rootURL = cachesDir.appendingPathComponent("TurboVideoCache", isDirectory: true)
        self.ramSlab = TurboRAMSlab(maxBytes: TurboVideoConfigStore.shared.current.ramWindowBytes)
        self.diskQueue.async { [rootURL = self.rootURL] in
            try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }
        self.scheduleBackgroundMaintenance()
    }

    /// Pure in-memory lookup/creation — zero blocking disk calls on Main Thread.
    public func entry(
        mediaKey: String,
        totalSize: Int64,
        mimeType: String,
        upstream: TurboChunkUpstream,
        telemetry: TurboTelemetryTracker? = nil
    ) -> TurboSparseCacheEntry {
        self.lock.lock()
        if let existing = self.entries[mediaKey] {
            self.lock.unlock()
            existing.attach(upstream: upstream, telemetry: telemetry)
            return existing
        }
        let dir = self.directoryURL(for: mediaKey)
        let entry = TurboSparseCacheEntry(
            manager: self,
            directoryURL: dir,
            mediaKey: mediaKey,
            totalSize: totalSize,
            chunkSize: Self.defaultChunkSize,
            mimeType: mimeType,
            upstream: upstream,
            telemetry: telemetry
        )
        self.entries[mediaKey] = entry
        self.lock.unlock()
        return entry
    }

    public func existingEntry(mediaKey: String) -> TurboSparseCacheEntry? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.entries[mediaKey]
    }

    public func totalDiskUsageBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: self.rootURL,
            includingPropertiesForKeys: [.fileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey]) {
                total += Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
            }
        }
        return total
    }

    public func clearAllDiskAndRAMCache() {
        self.ramSlab.purgeAll()
        self.lock.lock()
        let toClose = Array(self.entries.values)
        self.entries.removeAll()
        self.lock.unlock()

        for entry in toClose {
            entry.close()
        }
        self.diskQueue.async { [rootURL = self.rootURL] in
            try? FileManager.default.removeItem(at: rootURL)
            try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }
    }

    public func evictIfOverQuota() {
        let maxBytes = TurboVideoConfigStore.shared.current.maxLocalDiskCacheBytes
        self.ramSlab.updateLimit(maxBytes: TurboVideoConfigStore.shared.current.ramWindowBytes)

        let fm = FileManager.default
        guard let subs = try? fm.contentsOfDirectory(at: self.rootURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return
        }
        var items: [(url: URL, key: String, size: Int64, lastAccess: Int64)] = []
        var total: Int64 = 0

        for dir in subs {
            let metaURL = dir.appendingPathComponent("meta.json")
            let dataURL = dir.appendingPathComponent("data.bin")
            var lastAccess: Int64 = 0
            var key = ""
            if let raw = try? Data(contentsOf: metaURL),
               let meta = try? JSONDecoder().decode(TurboEntryMetadata.self, from: raw) {
                lastAccess = meta.lastAccessUnix
                key = meta.key
            }
            var sz: Int64 = 0
            if let vals = try? dataURL.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey]) {
                sz = Int64(vals.fileAllocatedSize ?? vals.fileSize ?? 0)
            }
            total += sz
            items.append((dir, key, sz, lastAccess))
        }

        guard total > maxBytes else { return }
        items.sort { $0.lastAccess < $1.lastAccess }

        for it in items where total > maxBytes {
            var entryToClose: TurboSparseCacheEntry?
            self.lock.lock()
            if let active = self.entries[it.key], active.hasActiveReaders {
                self.lock.unlock()
                continue
            }
            entryToClose = self.entries.removeValue(forKey: it.key)
            self.lock.unlock()

            entryToClose?.close()
            try? fm.removeItem(at: it.url)
            total -= it.size
        }
    }

    private func directoryURL(for mediaKey: String) -> URL {
        let digest = SHA256.hash(data: Data(mediaKey.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return self.rootURL.appendingPathComponent(hex, isDirectory: true)
    }

    private func scheduleBackgroundMaintenance() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15.0) { [weak self] in
            self?.evictIfOverQuota()
        }
    }
}

/// Sparse-file cached video entry supporting parallel chunk workers, coalescing waiters, and seek preemption.
/// Lazily opens its POSIX file descriptor and restores metadata on `diskQueue` so Main Thread init is 0ms.
public final class TurboSparseCacheEntry {
    private final class InflightFetch {
        var waiters: [(Result<(Data, TurboDataRoute), Error>) -> Void] = []
        var cancellable: TurboCancellable?
        var isBackgroundOnly: Bool = false
    }

    private unowned let manager: TurboSparseCacheManager
    private let directoryURL: URL
    private let dataURL: URL
    private let metaURL: URL

    public let mediaKey: String
    public let totalSize: Int64
    public let chunkSize: Int
    public let numChunks: Int
    public let mimeType: String

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var activeIOOps: Int = 0
    private var diskStateReady = false
    private var diskInitInFlight = false
    private var diskInitWaiters: [() -> Void] = []

    private var bitmap: [UInt8]
    private var completedChunksCount: Int = 0
    private var layout: TurboMP4Layout = .unknown
    private var upstream: TurboChunkUpstream
    private weak var telemetry: TurboTelemetryTracker?
    private var inflight: [Int: InflightFetch] = [:]
    private var lookaheadGeneration: UInt64 = 0
    private var isPrefetchActive: Bool = false
    private var lookaheadAnchorOffset: Int64 = -1
    private var activeDemandReads: Int = 0
    private var activeReaderCount: Int = 0
    private var lastPersist: CFAbsoluteTime = 0
    private var lastRangePublish: CFAbsoluteTime = 0
    private var isClosed = false

    private let cachedRangesPromise = ValuePromise<RangeSet<Int64>>(RangeSet<Int64>(), ignoreRepeated: true)
    public var cachedRangesSignal: Signal<RangeSet<Int64>, NoError> {
        return self.cachedRangesPromise.get()
    }

    public var hasActiveReaders: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.activeReaderCount > 0
    }

    init(
        manager: TurboSparseCacheManager,
        directoryURL: URL,
        mediaKey: String,
        totalSize: Int64,
        chunkSize: Int,
        mimeType: String,
        upstream: TurboChunkUpstream,
        telemetry: TurboTelemetryTracker?
    ) {
        self.manager = manager
        self.directoryURL = directoryURL
        self.dataURL = directoryURL.appendingPathComponent("data.bin")
        self.metaURL = directoryURL.appendingPathComponent("meta.json")
        self.mediaKey = mediaKey
        self.totalSize = totalSize
        self.chunkSize = chunkSize
        self.numChunks = max(1, Int((totalSize + Int64(chunkSize) - 1) / Int64(chunkSize)))
        self.mimeType = mimeType
        self.upstream = upstream
        self.telemetry = telemetry

        let bitmapBytes = (self.numChunks + 7) / 8
        self.bitmap = [UInt8](repeating: 0, count: bitmapBytes)

        // Kick off lazy disk restore asynchronously on diskQueue (never blocks Main Thread!)
        self.ensureDiskReady { }
    }

    deinit {
        self.close()
    }

    private func ensureDiskReady(_ completion: @escaping () -> Void) {
        self.lock.lock()
        if self.diskStateReady || self.isClosed {
            self.lock.unlock()
            completion()
            return
        }
        self.diskInitWaiters.append(completion)
        if self.diskInitInFlight {
            self.lock.unlock()
            return
        }
        self.diskInitInFlight = true
        let dirURL = self.directoryURL
        let metaURL = self.metaURL
        let dataURL = self.dataURL
        let expectedTotalSize = self.totalSize
        let expectedChunkSize = self.chunkSize
        let expectedBitmapBytes = (self.numChunks + 7) / 8
        self.lock.unlock()

        self.manager.diskQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

            var restoredBitmap: [UInt8]?
            var restoredLayout: TurboMP4Layout = .unknown
            if let raw = try? Data(contentsOf: metaURL),
               let meta = try? JSONDecoder().decode(TurboEntryMetadata.self, from: raw),
               meta.totalSize == expectedTotalSize,
               meta.chunkSize == expectedChunkSize,
               let bData = Data(base64Encoded: meta.bitmapBase64),
               bData.count == expectedBitmapBytes {
                restoredBitmap = [UInt8](bData)
                restoredLayout = meta.layout
            }

            let openedFD = Darwin.open(dataURL.path, O_RDWR | O_CREAT, mode_t(0o644))

            var waiters: [() -> Void] = []
            var rangesToPublish: RangeSet<Int64>?

            self.lock.lock()
            if self.isClosed {
                self.diskStateReady = true
                self.diskInitInFlight = false
                waiters = self.diskInitWaiters
                self.diskInitWaiters.removeAll()
                self.lock.unlock()
                if openedFD >= 0 {
                    Darwin.close(openedFD)
                }
                for w in waiters { w() }
                return
            }

            self.fd = openedFD
            if let restored = restoredBitmap {
                var count = 0
                for i in 0 ..< self.bitmap.count {
                    self.bitmap[i] |= restored[i]
                }
                for i in 0 ..< self.numChunks {
                    if self.hasChunkLocked(i) {
                        count += 1
                    }
                }
                self.completedChunksCount = count
                if self.layout == .unknown {
                    self.layout = restoredLayout
                }
                if count > 0 {
                    rangesToPublish = self.buildRangeSetLocked()
                }
            }
            self.diskStateReady = true
            self.diskInitInFlight = false
            waiters = self.diskInitWaiters
            self.diskInitWaiters.removeAll()
            self.lock.unlock()

            if let rangesToPublish {
                self.cachedRangesPromise.set(rangesToPublish)
            }
            for w in waiters {
                w()
            }
        }
    }

    public func attach(upstream: TurboChunkUpstream, telemetry: TurboTelemetryTracker?) {
        self.lock.lock()
        self.upstream = upstream
        if let telemetry {
            self.telemetry = telemetry
        }
        self.lock.unlock()
    }

    public func beginReader() {
        self.lock.lock()
        self.activeReaderCount += 1
        self.lock.unlock()
    }

    public func endReader() {
        self.lock.lock()
        self.activeReaderCount = max(0, self.activeReaderCount - 1)
        self.lock.unlock()
    }

    public var cachedPercent: Double {
        self.lock.lock()
        let done = self.completedChunksCount
        self.lock.unlock()
        guard self.numChunks > 0 else { return 0.0 }
        return Double(done) * 100.0 / Double(self.numChunks)
    }

    public var currentLayout: TurboMP4Layout {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.layout
    }

    public var isFullyCached: Bool {
        self.lock.lock()
        let done = self.completedChunksCount >= self.numChunks
        self.lock.unlock()
        return done
    }

    /// Reads exact byte slice [offset, offset + length) from L1 RAM -> L2 Disk -> Parallel Upstream
    /// at HIGHEST priority, cancelling stale prefetch immediately when AVPlayer jumps to a real seek offset.
    public func readSlice(
        offset: Int64,
        length: Int,
        scheduleLookahead: Bool = true,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> TurboCancellable {
        guard offset < self.totalSize, length > 0 else {
            completion(.success(Data()))
            return TurboClosureCancellable {}
        }
        let clampedLen = Int(min(Int64(length), self.totalSize - offset))
        let startChunk = Int(offset / Int64(self.chunkSize))
        let endChunk = Int((offset + Int64(clampedLen) - 1) / Int64(self.chunkSize))

        // If AVPlayer jumped far away from previous lookahead anchor (real stco seek offset!),
        // immediately cancel stale background prefetch tasks so 100% of bandwidth serves this seek!
        var jumpedFar = false
        if scheduleLookahead {
            self.lock.lock()
            if self.lookaheadAnchorOffset >= 0 && abs(offset - self.lookaheadAnchorOffset) > 4 * 1024 * 1024 {
                jumpedFar = true
                self.lookaheadAnchorOffset = offset
            } else if self.lookaheadAnchorOffset < 0 {
                self.lookaheadAnchorOffset = offset
            } else {
                self.lookaheadAnchorOffset = max(self.lookaheadAnchorOffset, offset)
            }
            self.lock.unlock()
            if jumpedFar {
                self.cancelStaleBackgroundPrefetches()
            }
        }

        self.lock.lock()
        self.activeDemandReads += 1
        self.lock.unlock()

        let wrappedCompletion: (Result<Data, Error>) -> Void = { [weak self] res in
            if let self {
                self.lock.lock()
                self.activeDemandReads = max(0, self.activeDemandReads - 1)
                self.lock.unlock()
                if scheduleLookahead, case .success = res {
                    self.triggerParallelLookahead(fromOffset: offset + Int64(clampedLen))
                }
            }
            completion(res)
        }

        if startChunk == endChunk {
            let innerOff = Int(offset % Int64(self.chunkSize))
            return self.fetchOrReadChunk(index: startChunk, isDemand: true) { result in
                switch result {
                case let .success((chunkData, _)):
                    let safeEnd = min(chunkData.count, innerOff + clampedLen)
                    if innerOff >= safeEnd {
                        wrappedCompletion(.success(Data()))
                    } else {
                        wrappedCompletion(.success(chunkData.subdata(in: innerOff ..< safeEnd)))
                    }
                case let .failure(err):
                    wrappedCompletion(.failure(err))
                }
            }
        }

        // Multi-chunk slice assembly (fetches all spanned chunks in parallel at high priority)
        let group = DispatchGroup()
        let stateLock = NSLock()
        var parts = [Int: Data]()
        var firstError: Error?
        var cancelled = false
        var handles: [TurboCancellable] = []

        for idx in startChunk ... endChunk {
            group.enter()
            let h = self.fetchOrReadChunk(index: idx, isDemand: true) { result in
                stateLock.lock()
                switch result {
                case let .success((d, _)):
                    parts[idx] = d
                case let .failure(e):
                    if firstError == nil { firstError = e }
                }
                stateLock.unlock()
                group.leave()
            }
            handles.append(h)
        }

        group.notify(queue: self.manager.diskQueue) {
            stateLock.lock()
            let isCancelled = cancelled
            let err = firstError
            stateLock.unlock()
            if isCancelled {
                self.lock.lock()
                self.activeDemandReads = max(0, self.activeDemandReads - 1)
                self.lock.unlock()
                return
            }
            if let err {
                wrappedCompletion(.failure(err))
                return
            }
            var combined = Data(capacity: clampedLen)
            var cur = offset
            let end = offset + Int64(clampedLen)
            while cur < end {
                let idx = Int(cur / Int64(self.chunkSize))
                guard let chunkData = parts[idx] else { break }
                let localStart = Int(cur % Int64(self.chunkSize))
                let take = min(chunkData.count - localStart, Int(end - cur))
                if take <= 0 { break }
                combined.append(chunkData.subdata(in: localStart ..< (localStart + take)))
                cur += Int64(take)
            }
            wrappedCompletion(.success(combined))
        }

        return TurboClosureCancellable {
            stateLock.lock()
            cancelled = true
            stateLock.unlock()
            for h in handles { h.cancel() }
        }
    }

    /// Cancels ALL stale background prefetch HTTP tasks immediately without guessing a wrong linear byte offset.
    /// Lets AVPlayer's exact stco byte request execute first with 100% of pipe bandwidth!
    public func cancelPrefetchForSeek() {
        self.cancelStaleBackgroundPrefetches()
        self.lock.lock()
        self.lookaheadAnchorOffset = -1
        let up = self.upstream
        self.lock.unlock()
        up.notifySeekPreempt(byteOffset: -1)
    }

    private func cancelStaleBackgroundPrefetches() {
        var toCancel: [TurboCancellable] = []
        var keysToRemove: [Int] = []
        self.lock.lock()
        self.lookaheadGeneration &+= 1
        self.isPrefetchActive = false
        for (idx, inf) in self.inflight where inf.isBackgroundOnly {
            if let c = inf.cancellable {
                toCancel.append(c)
            }
            keysToRemove.append(idx)
        }
        for idx in keysToRemove {
            self.inflight.removeValue(forKey: idx)
        }
        self.lock.unlock()

        for c in toCancel {
            c.cancel()
        }
    }

    /// Cancels stale background lookahead and focuses workers on an explicit byte offset.
    public func preemptSeek(toByteOffset byteOffset: Int64) {
        self.cancelStaleBackgroundPrefetches()
        self.lock.lock()
        self.lookaheadAnchorOffset = byteOffset
        let gen = self.lookaheadGeneration
        let up = self.upstream
        self.lock.unlock()

        up.notifySeekPreempt(byteOffset: byteOffset)
        self.runParallelPrefetch(fromOffset: byteOffset, byteBudget: 8 * 1024 * 1024, generation: gen)
    }

    /// Space-for-time: pull the entire video (or head+tail window) into L2 SSD at background priority.
    public func prefetchWindow(fromOffset: Int64, length: Int64) {
        self.lock.lock()
        let gen = self.lookaheadGeneration
        self.lock.unlock()
        self.runParallelPrefetch(fromOffset: fromOffset, byteBudget: length, generation: gen)
    }

    /// Probes chunk 0 first at high priority, then pulls tail moov (6MB for huge >256MB files, 2MB otherwise) + head window.
    public func smartWarmup(headBytes: Int64, fullMaxBytes: Int64) {
        _ = self.fetchOrReadChunk(index: 0, isDemand: true) { [weak self] result in
            guard let self, case .success = result else { return }
            if self.currentLayout == .tailMoov {
                let tailWant: Int64 = (self.totalSize > 256 * 1024 * 1024) ? (6 * 1024 * 1024) : (2 * 1024 * 1024)
                let tailLen = min(self.totalSize, tailWant)
                self.prefetchWindow(fromOffset: max(0, self.totalSize - tailLen), length: tailLen)
            }
            let targetBytes: Int64 = (self.totalSize <= fullMaxBytes) ? self.totalSize : headBytes
            if targetBytes > Int64(self.chunkSize) {
                self.prefetchWindow(fromOffset: Int64(self.chunkSize), length: targetBytes - Int64(self.chunkSize))
            }
        }
    }

    private func triggerParallelLookahead(fromOffset: Int64) {
        guard fromOffset < self.totalSize else { return }
        self.lock.lock()
        if self.isPrefetchActive {
            self.lock.unlock()
            return
        }
        let gen = self.lookaheadGeneration
        self.lock.unlock()

        let edgeReady = TurboVideoConfigStore.shared.isEdgeConfigured
        let windowSize: Int64 = edgeReady
            ? (TurboVideoConfigStore.shared.current.enableWifiFullPreload ? 24 * 1024 * 1024 : 12 * 1024 * 1024)
            : 6 * 1024 * 1024
        let budget = min(self.totalSize - fromOffset, windowSize)
        self.runParallelPrefetch(fromOffset: fromOffset, byteBudget: budget, generation: gen)
    }

    private func runParallelPrefetch(fromOffset: Int64, byteBudget: Int64, generation: UInt64) {
        guard byteBudget > 0, fromOffset < self.totalSize else { return }
        self.ensureDiskReady { [weak self] in
            guard let self else { return }
            let safeStart = max(0, fromOffset)
            let safeEnd = min(self.totalSize, safeStart + byteBudget)
            let startIdx = Int(safeStart / Int64(self.chunkSize))
            let endIdx = Int((safeEnd - 1) / Int64(self.chunkSize))

            var missing: [Int] = []
            self.lock.lock()
            if self.isClosed || self.lookaheadGeneration != generation {
                self.lock.unlock()
                return
            }
            for idx in startIdx ... min(endIdx, self.numChunks - 1) {
                if !self.hasChunkLocked(idx) && self.inflight[idx] == nil {
                    missing.append(idx)
                }
            }
            if missing.isEmpty {
                self.lock.unlock()
                return
            }
            self.isPrefetchActive = true
            self.lock.unlock()

            let edgeReady = TurboVideoConfigStore.shared.isEdgeConfigured
            // Reserve headroom for foreground AVPlayer demand reads by capping background prefetch at <= 4 workers
            let configured = edgeReady ? TurboVideoConfigStore.shared.current.parallelRangeConnections : 2
            let maxWorkers = max(1, min(4, configured))
            let workerCount = max(1, min(maxWorkers, missing.count))
            let queueLock = NSLock()
            var cursor = 0
            var remainingWorkers = workerCount

            for _ in 0 ..< workerCount {
                func finishWorker() {
                    queueLock.lock()
                    remainingWorkers -= 1
                    let allDone = (remainingWorkers == 0)
                    queueLock.unlock()
                    if allDone {
                        self.lock.lock()
                        if self.lookaheadGeneration == generation {
                            self.isPrefetchActive = false
                        }
                        self.lock.unlock()
                    }
                }
                func pumpNext() {
                    self.lock.lock()
                    let stale = self.isClosed || self.lookaheadGeneration != generation
                    self.lock.unlock()
                    if stale {
                        finishWorker()
                        return
                    }

                    queueLock.lock()
                    guard cursor < missing.count else {
                        queueLock.unlock()
                        finishWorker()
                        return
                    }
                    let idx = missing[cursor]
                    cursor += 1
                    queueLock.unlock()

                    _ = self.fetchOrReadChunk(index: idx, isDemand: false) { _ in
                        self.manager.diskQueue.async {
                            pumpNext()
                        }
                    }
                }
                self.manager.diskQueue.async {
                    pumpNext()
                }
            }
        }
    }

    private func fetchOrReadChunk(
        index: Int,
        isDemand: Bool,
        completion: @escaping (Result<(Data, TurboDataRoute), Error>) -> Void
    ) -> TurboCancellable {
        guard index >= 0 && index < self.numChunks else {
            completion(.success((Data(), .l1RAM)))
            return TurboClosureCancellable {}
        }

        let rKey = "\(self.mediaKey)#\(index)"
        if let hot = self.manager.ramSlab.get(rKey) {
            self.telemetry?.recordChunkTransfer(bytes: hot.count, elapsedSeconds: 0.0001, route: .l1RAM)
            completion(.success((hot, .l1RAM)))
            return TurboClosureCancellable {}
        }

        self.ensureDiskReady { [weak self] in
            guard let self else {
                completion(.failure(NSError(domain: "TurboSparseCache", code: -1)))
                return
            }
            self.fetchOrReadChunkAfterDiskReady(index: index, rKey: rKey, isDemand: isDemand, completion: completion)
        }
        return TurboClosureCancellable {}
    }

    private func fetchOrReadChunkAfterDiskReady(
        index: Int,
        rKey: String,
        isDemand: Bool,
        completion: @escaping (Result<(Data, TurboDataRoute), Error>) -> Void
    ) {
        if let hot = self.manager.ramSlab.get(rKey) {
            self.telemetry?.recordChunkTransfer(bytes: hot.count, elapsedSeconds: 0.0001, route: .l1RAM)
            completion(.success((hot, .l1RAM)))
            return
        }

        self.lock.lock()
        if self.isClosed {
            self.lock.unlock()
            completion(.failure(NSError(domain: "TurboSparseCache", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cache closed"])))
            return
        }

        // L2 Disk hit (safe refcounted fd on serial diskQueue — never blocks Main Thread or races with close!)
        if self.hasChunkLocked(index), self.fd >= 0 {
            let (off, len) = self.chunkBounds(index)
            let localFD = self.fd
            self.activeIOOps += 1
            self.lock.unlock()

            self.manager.diskQueue.async { [weak self] in
                guard let self else { return }
                let t0 = CFAbsoluteTimeGetCurrent()
                var data = Data(count: len)
                let readBytes: Int = data.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.pread(localFD, base, len, off_t(off))
                }
                self.finishIOOp()
                if readBytes > 0 {
                    if readBytes < len {
                        data.count = readBytes
                    }
                    self.manager.ramSlab.put(rKey, data: data)
                    self.telemetry?.recordChunkTransfer(bytes: data.count, elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0, route: .l2Disk)
                    completion(.success((data, .l2Disk)))
                } else {
                    self.lock.lock()
                    self.clearChunkLocked(index)
                    self.lock.unlock()
                    self.fetchOrReadChunkAfterDiskReady(index: index, rKey: rKey, isDemand: isDemand, completion: completion)
                }
            }
            return
        }

        // Coalesce in-flight chunk fetch; promote to non-cancellable if a foreground demand read joins!
        if let existing = self.inflight[index] {
            if isDemand {
                existing.isBackgroundOnly = false
            }
            existing.waiters.append(completion)
            self.lock.unlock()
            return
        }

        let inflightObj = InflightFetch()
        inflightObj.isBackgroundOnly = !isDemand
        inflightObj.waiters.append(completion)
        self.inflight[index] = inflightObj
        let up = self.upstream
        let (off, len) = self.chunkBounds(index)
        self.lock.unlock()

        let startedAt = CFAbsoluteTimeGetCurrent()
        let upstreamCancel = up.fetchChunk(offset: off, length: len, isHighPriority: isDemand) { [weak self] result in
            guard let self else { return }
            let elapsed = CFAbsoluteTimeGetCurrent() - startedAt

            var trimmedData: Data?
            var hitRoute: TurboDataRoute = .l2Disk
            var finalResult = result

            if case let .success((rawData, route)) = result {
                let data = rawData.count > len ? rawData.prefix(len) : rawData
                trimmedData = data
                hitRoute = route
                finalResult = .success((data, route))

                self.lock.lock()
                let localFD = self.isClosed ? -1 : self.fd
                if localFD >= 0 && !data.isEmpty {
                    self.activeIOOps += 1
                }
                self.lock.unlock()

                if localFD >= 0 && !data.isEmpty {
                    self.manager.diskQueue.async { [weak self] in
                        guard let self else { return }
                        let wrote: Int = data.withUnsafeBytes { rawBuf -> Int in
                            guard let base = rawBuf.baseAddress else { return 0 }
                            return Darwin.pwrite(localFD, base, data.count, off_t(off))
                        }
                        self.finishIOOp()
                        if wrote == data.count {
                            self.markChunkPersisted(index: index, data: data)
                        }
                    }
                }
            }

            // Deliver immediately from RAM to waiting proxy/player without waiting for disk flush!
            self.lock.lock()
            let removed = self.inflight[index] === inflightObj ? self.inflight.removeValue(forKey: index) : nil
            let waiters = removed?.waiters ?? inflightObj.waiters
            if let data = trimmedData, index == 0 && self.layout == .unknown {
                self.layout = TurboMP4Layout.inspect(prefix: data)
            }
            self.lock.unlock()

            if let data = trimmedData {
                self.manager.ramSlab.put(rKey, data: data)
                self.telemetry?.recordChunkTransfer(bytes: data.count, elapsedSeconds: elapsed, route: hitRoute)
            }

            for w in waiters {
                w(finalResult)
            }
        }

        self.lock.lock()
        if self.inflight[index] === inflightObj {
            inflightObj.cancellable = upstreamCancel
            self.lock.unlock()
        } else {
            // Already cancelled by a seek before fetchChunk returned!
            self.lock.unlock()
            upstreamCancel.cancel()
        }
    }

    private func markChunkPersisted(index: Int, data: Data) {
        var metaToPersist: TurboEntryMetadata?
        var rangesToPublish: RangeSet<Int64>?

        self.lock.lock()
        if !self.isClosed {
            if !self.hasChunkLocked(index) {
                self.setChunkLocked(index)
                self.completedChunksCount += 1
            }
            if index == 0 && self.layout == .unknown {
                self.layout = TurboMP4Layout.inspect(prefix: data)
            }
            let now = CFAbsoluteTimeGetCurrent()
            if (now - self.lastPersist) >= 2.0 || self.completedChunksCount == self.numChunks {
                self.lastPersist = now
                metaToPersist = self.makeMetadataSnapshotLocked()
            }
            if (now - self.lastRangePublish) >= 0.25 || self.completedChunksCount <= 2 || self.completedChunksCount == self.numChunks {
                self.lastRangePublish = now
                rangesToPublish = self.buildRangeSetLocked()
            }
        }
        self.lock.unlock()

        if let rangesToPublish {
            self.cachedRangesPromise.set(rangesToPublish)
        }
        if let metaToPersist {
            self.writeMetadataToDisk(metaToPersist)
        }
    }

    private func finishIOOp() {
        var fdToClose: Int32 = -1
        self.lock.lock()
        self.activeIOOps = max(0, self.activeIOOps - 1)
        if self.activeIOOps == 0 && self.isClosed && self.fd >= 0 {
            fdToClose = self.fd
            self.fd = -1
        }
        self.lock.unlock()
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }

    public func close() {
        var fdToClose: Int32 = -1
        self.lock.lock()
        guard !self.isClosed else {
            self.lock.unlock()
            return
        }
        self.isClosed = true
        self.lookaheadGeneration &+= 1
        let inflightCopy = self.inflight
        self.inflight.removeAll()
        let meta = self.diskStateReady ? self.makeMetadataSnapshotLocked() : nil
        if self.activeIOOps == 0 && self.fd >= 0 {
            fdToClose = self.fd
            self.fd = -1
        }
        self.lock.unlock()

        for (_, inf) in inflightCopy {
            inf.cancellable?.cancel()
        }
        if let meta {
            self.manager.diskQueue.async { [metaURL = self.metaURL] in
                Self.writeMetadata(meta, to: metaURL)
            }
        }
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }

    private func chunkBounds(_ index: Int) -> (Int64, Int) {
        let off = Int64(index) * Int64(self.chunkSize)
        let len = Int(min(Int64(self.chunkSize), self.totalSize - off))
        return (off, len)
    }

    private func hasChunkLocked(_ index: Int) -> Bool {
        guard index >= 0 && index < self.numChunks else { return false }
        return (self.bitmap[index / 8] & (1 << (index % 8))) != 0
    }

    private func setChunkLocked(_ index: Int) {
        self.bitmap[index / 8] |= (1 << (index % 8))
    }

    private func clearChunkLocked(_ index: Int) {
        guard index >= 0 && index < self.numChunks else { return }
        if self.hasChunkLocked(index) {
            self.bitmap[index / 8] &= ~(1 << (index % 8))
            self.completedChunksCount = max(0, self.completedChunksCount - 1)
        }
    }

    private func buildRangeSetLocked() -> RangeSet<Int64> {
        var ranges = RangeSet<Int64>()
        var runStart: Int?
        for i in 0 ..< self.numChunks {
            if self.hasChunkLocked(i) {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                let bStart = Int64(s) * Int64(self.chunkSize)
                let bEnd = min(self.totalSize, Int64(i) * Int64(self.chunkSize))
                ranges.insert(contentsOf: bStart ..< bEnd)
                runStart = nil
            }
        }
        if let s = runStart {
            let bStart = Int64(s) * Int64(self.chunkSize)
            ranges.insert(contentsOf: bStart ..< self.totalSize)
        }
        return ranges
    }

    private func makeMetadataSnapshotLocked() -> TurboEntryMetadata {
        return TurboEntryMetadata(
            key: self.mediaKey,
            totalSize: self.totalSize,
            chunkSize: self.chunkSize,
            mimeType: self.mimeType,
            layout: self.layout,
            bitmapBase64: Data(self.bitmap).base64EncodedString(),
            lastAccessUnix: Int64(Date().timeIntervalSince1970)
        )
    }

    private func writeMetadataToDisk(_ meta: TurboEntryMetadata) {
        Self.writeMetadata(meta, to: self.metaURL)
    }

    private static func writeMetadata(_ meta: TurboEntryMetadata, to metaURL: URL) {
        if let raw = try? JSONEncoder().encode(meta) {
            let tmp = metaURL.appendingPathExtension("tmp")
            if (try? raw.write(to: tmp, options: .atomic)) != nil {
                try? FileManager.default.removeItem(at: metaURL)
                try? FileManager.default.moveItem(at: tmp, to: metaURL)
            }
        }
    }
}
