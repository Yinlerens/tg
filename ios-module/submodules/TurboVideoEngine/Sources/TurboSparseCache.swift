import Foundation
import UIKit
import Darwin
import CryptoKit
import RangeSet
import SwiftSignalKit

public protocol TurboChunkUpstream: AnyObject {
    func fetchChunk(offset: Int64, length: Int, completion: @escaping (Result<(Data, TurboDataRoute), Error>) -> Void) -> TurboCancellable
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
public final class TurboSparseCacheManager {
    public static let shared = TurboSparseCacheManager()

    public static let defaultChunkSize = 512 * 1024 // 512 KiB aligned with Korea VPS & Telegram MTProto

    private let rootURL: URL
    private let lock = NSLock()
    private var entries: [String: TurboSparseCacheEntry] = [:]
    let ramSlab: TurboRAMSlab
    let ioQueue = DispatchQueue(label: "org.telegram.turboVideo.sparseIO", qos: .userInitiated, attributes: .concurrent)

    private init() {
        let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.rootURL = cachesDir.appendingPathComponent("TurboVideoCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        self.ramSlab = TurboRAMSlab(maxBytes: TurboVideoConfigStore.shared.current.ramWindowBytes)
        self.scheduleBackgroundMaintenance()
    }

    public func entry(
        mediaKey: String,
        totalSize: Int64,
        mimeType: String,
        upstream: TurboChunkUpstream,
        telemetry: TurboTelemetryTracker? = nil
    ) throws -> TurboSparseCacheEntry {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let existing = self.entries[mediaKey] {
            existing.attach(upstream: upstream, telemetry: telemetry)
            return existing
        }
        let dir = self.directoryURL(for: mediaKey)
        let entry = try TurboSparseCacheEntry(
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
        for entry in self.entries.values {
            entry.close()
        }
        self.entries.removeAll()
        self.lock.unlock()
        try? FileManager.default.removeItem(at: self.rootURL)
        try? FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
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
            self.lock.lock()
            if let active = self.entries[it.key], active.hasActiveReaders {
                self.lock.unlock()
                continue
            }
            if let existing = self.entries.removeValue(forKey: it.key) {
                existing.close()
            }
            self.lock.unlock()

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
public final class TurboSparseCacheEntry {
    private final class InflightFetch {
        var waiters: [(Result<(Data, TurboDataRoute), Error>) -> Void] = []
        var cancellable: TurboCancellable?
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
    private var bitmap: [UInt8]
    private var completedChunksCount: Int = 0
    private var layout: TurboMP4Layout
    private var upstream: TurboChunkUpstream
    private weak var telemetry: TurboTelemetryTracker?
    private var inflight: [Int: InflightFetch] = [:]
    private var lookaheadGeneration: UInt64 = 0
    private var isPrefetchActive: Bool = false
    private var activeReaderCount: Int = 0
    private var lastPersist: CFAbsoluteTime = 0
    private var isClosed = false

    private let cachedRangesPromise = ValuePromise<RangeSet<Int64>>(RangeSet<Int64>(), ignoreRepeated: false)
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
    ) throws {
        self.manager = manager
        self.directoryURL = directoryURL
        self.dataURL = directoryURL.appendingPathComponent("data.bin")
        self.metaURL = directoryURL.appendingPathComponent("meta.json")
        self.mediaKey = mediaKey
        self.totalSize = totalSize
        self.chunkSize = chunkSize
        self.numChunks = Int((totalSize + Int64(chunkSize) - 1) / Int64(chunkSize))
        self.mimeType = mimeType
        self.upstream = upstream
        self.telemetry = telemetry

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let bitmapBytes = (self.numChunks + 7) / 8
        var restoredBitmap = [UInt8](repeating: 0, count: bitmapBytes)
        var restoredLayout: TurboMP4Layout = .unknown

        if let raw = try? Data(contentsOf: self.metaURL),
           let meta = try? JSONDecoder().decode(TurboEntryMetadata.self, from: raw),
           meta.totalSize == totalSize,
           meta.chunkSize == chunkSize,
           let bData = Data(base64Encoded: meta.bitmapBase64),
           bData.count == bitmapBytes {
            restoredBitmap = [UInt8](bData)
            restoredLayout = meta.layout
        }
        self.bitmap = restoredBitmap
        var count = 0
        for i in 0 ..< self.numChunks {
            if (restoredBitmap[i / 8] & (1 << (i % 8))) != 0 {
                count += 1
            }
        }
        self.completedChunksCount = count
        self.layout = restoredLayout

        // Open raw POSIX fd for lock-free pread/pwrite WITHOUT calling ftruncate(multi-GB) on main thread!
        let openedFD = Darwin.open(self.dataURL.path, O_RDWR | O_CREAT, mode_t(0o644))
        guard openedFD >= 0 else {
            throw NSError(domain: "TurboSparseCache", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to open cache file"])
        }
        self.fd = openedFD

        self.cachedRangesPromise.set(self.buildRangeSetLocked())
        self.manager.ioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let meta = self.makeMetadataSnapshotLocked()
            self.lock.unlock()
            self.writeMetadataToDisk(meta)
        }
    }

    deinit {
        self.close()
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
        defer { self.lock.unlock() }
        for i in 0 ..< self.numChunks {
            if !self.hasChunkLocked(i) { return false }
        }
        return true
    }

    /// Reads exact byte slice [offset, offset + length) from L1 RAM -> L2 Disk -> Parallel Upstream,
    /// while concurrently scheduling parallel lookahead ahead of the playhead.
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

        if scheduleLookahead {
            self.triggerParallelLookahead(fromOffset: offset + Int64(clampedLen))
        }

        if startChunk == endChunk {
            let innerOff = Int(offset % Int64(self.chunkSize))
            return self.fetchOrReadChunk(index: startChunk) { result in
                switch result {
                case let .success((chunkData, _)):
                    let safeEnd = min(chunkData.count, innerOff + clampedLen)
                    if innerOff >= safeEnd {
                        completion(.success(Data()))
                    } else {
                        completion(.success(chunkData.subdata(in: innerOff ..< safeEnd)))
                    }
                case let .failure(err):
                    completion(.failure(err))
                }
            }
        }

        // Multi-chunk slice assembly (fetches all spanned chunks in parallel)
        let group = DispatchGroup()
        let stateLock = NSLock()
        var parts = [Int: Data]()
        var firstError: Error?
        var cancelled = false
        var handles: [TurboCancellable] = []

        for idx in startChunk ... endChunk {
            group.enter()
            let h = self.fetchOrReadChunk(index: idx) { result in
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

        group.notify(queue: self.manager.ioQueue) {
            stateLock.lock()
            let isCancelled = cancelled
            let err = firstError
            stateLock.unlock()
            if isCancelled { return }
            if let err {
                completion(.failure(err))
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
            completion(.success(combined))
        }

        return TurboClosureCancellable {
            stateLock.lock()
            cancelled = true
            stateLock.unlock()
            for h in handles { h.cancel() }
        }
    }

    /// Cancels stale background lookahead and immediately focuses parallel workers on the seek target.
    public func preemptSeek(toByteOffset byteOffset: Int64) {
        self.lock.lock()
        self.lookaheadGeneration &+= 1
        self.isPrefetchActive = false
        let gen = self.lookaheadGeneration
        let up = self.upstream
        self.lock.unlock()

        up.notifySeekPreempt(byteOffset: byteOffset)
        self.runParallelPrefetch(fromOffset: byteOffset, byteBudget: 16 * 1024 * 1024, generation: gen)
    }

    /// Space-for-time: pull the entire video (or head+tail window) aggressively into L2 SSD.
    public func prefetchWindow(fromOffset: Int64, length: Int64) {
        self.lock.lock()
        let gen = self.lookaheadGeneration
        self.lock.unlock()
        self.runParallelPrefetch(fromOffset: fromOffset, byteBudget: length, generation: gen)
    }

    /// Probes chunk 0 first (avoiding starving chunk 0 behind background workers), then pulls tail moov + head window.
    public func smartWarmup(headBytes: Int64, fullMaxBytes: Int64) {
        _ = self.fetchOrReadChunk(index: 0) { [weak self] result in
            guard let self, case .success = result else { return }
            if self.currentLayout == .tailMoov {
                let tailLen = min(self.totalSize, Int64(2 * 1024 * 1024))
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

        // Use larger lookahead when Korea VPS edge is active; keep moderate window on local MTProto to avoid starving playhead
        let edgeReady = TurboVideoConfigStore.shared.isEdgeConfigured
        let windowSize: Int64 = edgeReady
            ? (TurboVideoConfigStore.shared.current.enableWifiFullPreload ? 32 * 1024 * 1024 : 16 * 1024 * 1024)
            : 8 * 1024 * 1024
        let budget = min(self.totalSize - fromOffset, windowSize)
        self.runParallelPrefetch(fromOffset: fromOffset, byteBudget: budget, generation: gen)
    }

    private func runParallelPrefetch(fromOffset: Int64, byteBudget: Int64, generation: UInt64) {
        guard byteBudget > 0, fromOffset < self.totalSize else { return }
        let safeStart = max(0, fromOffset)
        let safeEnd = min(self.totalSize, safeStart + byteBudget)
        let startIdx = Int(safeStart / Int64(self.chunkSize))
        let endIdx = Int((safeEnd - 1) / Int64(self.chunkSize))

        var missing: [Int] = []
        self.lock.lock()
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
        let maxWorkers = edgeReady ? TurboVideoConfigStore.shared.current.parallelRangeConnections : 2
        let workerCount = max(1, min(maxWorkers, missing.count))
        let queueLock = NSLock()
        var cursor = 0
        var remainingWorkers = workerCount

        for _ in 0 ..< workerCount {
            self.manager.ioQueue.async { [weak self] in
                func finishWorker() {
                    guard let self else { return }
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
                    guard let self else { return }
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

                    _ = self.fetchOrReadChunk(index: idx) { _ in
                        pumpNext()
                    }
                }
                pumpNext()
            }
        }
    }

    private func fetchOrReadChunk(
        index: Int,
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

        self.lock.lock()
        if self.isClosed {
            self.lock.unlock()
            completion(.failure(NSError(domain: "TurboSparseCache", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cache closed"])))
            return TurboClosureCancellable {}
        }

        // L2 Disk hit (lock-free pread on background ioQueue — never stalls main thread!)
        if self.hasChunkLocked(index), self.fd >= 0 {
            let (off, len) = self.chunkBounds(index)
            let localFD = self.fd
            self.lock.unlock()
            self.manager.ioQueue.async { [weak self] in
                guard let self else { return }
                let t0 = CFAbsoluteTimeGetCurrent()
                var data = Data(count: len)
                let readBytes: Int = data.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.pread(localFD, base, len, off_t(off))
                }
                if readBytes > 0 {
                    if readBytes < len {
                        data.count = readBytes
                    }
                    self.manager.ramSlab.put(rKey, data: data)
                    self.telemetry?.recordChunkTransfer(bytes: data.count, elapsedSeconds: CFAbsoluteTimeGetCurrent() - t0, route: .l2Disk)
                    completion(.success((data, .l2Disk)))
                } else {
                    completion(.failure(NSError(domain: "TurboSparseCache", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "pread failed"])))
                }
            }
            return TurboClosureCancellable {}
        }

        // Coalesce in-flight chunk fetch
        if let existing = self.inflight[index] {
            existing.waiters.append(completion)
            self.lock.unlock()
            return TurboClosureCancellable {}
        }

        let inflightObj = InflightFetch()
        inflightObj.waiters.append(completion)
        self.inflight[index] = inflightObj
        let up = self.upstream
        let (off, len) = self.chunkBounds(index)
        self.lock.unlock()

        let startedAt = CFAbsoluteTimeGetCurrent()
        let upstreamCancel = up.fetchChunk(offset: off, length: len) { [weak self] result in
            guard let self else { return }
            let elapsed = CFAbsoluteTimeGetCurrent() - startedAt
            var finalResult = result

            // Perform pwrite WITHOUT holding self.lock so UI / concurrent readers NEVER block on disk write!
            var writeErr: Error?
            var trimmedData: Data?
            var hitRoute: TurboDataRoute = .l2Disk
            if case let .success((rawData, route)) = result {
                let data = rawData.count > len ? rawData.prefix(len) : rawData
                trimmedData = data
                hitRoute = route
                self.lock.lock()
                let localFD = self.isClosed ? -1 : self.fd
                self.lock.unlock()
                if localFD >= 0 && !data.isEmpty {
                    let wrote: Int = data.withUnsafeBytes { rawBuf -> Int in
                        guard let base = rawBuf.baseAddress else { return 0 }
                        return Darwin.pwrite(localFD, base, data.count, off_t(off))
                    }
                    if wrote != data.count {
                        writeErr = NSError(domain: "TurboSparseCache", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "pwrite short write"])
                    }
                }
            }

            var metaToPersist: TurboEntryMetadata?
            var rangesToPublish: RangeSet<Int64>?

            self.lock.lock()
            let waiters = self.inflight.removeValue(forKey: index)?.waiters ?? []
            if let data = trimmedData, writeErr == nil, !self.isClosed {
                if !self.hasChunkLocked(index) {
                    self.setChunkLocked(index)
                    self.completedChunksCount += 1
                }
                if index == 0 && self.layout == .unknown {
                    self.layout = TurboMP4Layout.inspect(prefix: data)
                }
                let now = CFAbsoluteTimeGetCurrent()
                if (now - self.lastPersist) >= 1.5 {
                    self.lastPersist = now
                    metaToPersist = self.makeMetadataSnapshotLocked()
                }
                rangesToPublish = self.buildRangeSetLocked()
                finalResult = .success((data, hitRoute))
            } else if let writeErr {
                finalResult = .failure(writeErr)
            }
            self.lock.unlock()

            if let data = trimmedData, writeErr == nil {
                self.manager.ramSlab.put(rKey, data: data)
                self.telemetry?.recordChunkTransfer(bytes: data.count, elapsedSeconds: elapsed, route: hitRoute)
            }
            if let rangesToPublish {
                self.cachedRangesPromise.set(rangesToPublish)
            }
            if let metaToPersist {
                self.manager.ioQueue.async { [weak self] in
                    self?.writeMetadataToDisk(metaToPersist)
                }
            }

            for w in waiters {
                w(finalResult)
            }
        }

        self.lock.lock()
        inflightObj.cancellable = upstreamCancel
        self.lock.unlock()

        return TurboClosureCancellable {}
    }

    public func close() {
        self.lock.lock()
        guard !self.isClosed else {
            self.lock.unlock()
            return
        }
        self.isClosed = true
        self.lookaheadGeneration &+= 1
        let inflightCopy = self.inflight
        self.inflight.removeAll()
        let meta = self.makeMetadataSnapshotLocked()
        let fdToClose = self.fd
        self.fd = -1
        self.lock.unlock()

        for (_, inf) in inflightCopy {
            inf.cancellable?.cancel()
        }
        self.writeMetadataToDisk(meta)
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
        if let raw = try? JSONEncoder().encode(meta) {
            let tmp = self.metaURL.appendingPathExtension("tmp")
            if (try? raw.write(to: tmp, options: .atomic)) != nil {
                try? FileManager.default.removeItem(at: self.metaURL)
                try? FileManager.default.moveItem(at: tmp, to: self.metaURL)
            }
        }
    }
}
