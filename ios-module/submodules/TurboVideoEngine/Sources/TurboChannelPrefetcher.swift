import Foundation
import UIKit
import Network
import Postbox
import TelegramCore

/// Phase 3 Predictive Feed Prefetcher:
/// 1. Accepts upcoming video candidates as user scrolls a chat/channel (debounced).
/// 2. Notifies Korea VPS `/api/v1/prefetch` to pre-pull them into L3 Korea SSD (space-for-time).
/// 3. Pre-warms first 4–8 MiB (or full <60MB on Wi-Fi) into iOS L2 SSD cache for 0ms instant tap-to-play.
/// 4. Automatically pauses prefetching during fast scrolling or when a fullscreen video claims exclusive bandwidth.
public final class TurboChannelPrefetcher {
    public static let shared = TurboChannelPrefetcher()

    private let lock = NSLock()
    private let pathMonitor = NWPathMonitor()
    private var isOnWiFi: Bool = true
    private var isFullscreenPriorityActive: Bool = false
    private var debounceWorkItem: DispatchWorkItem?
    private var lastPrefetchedKeys: [String] = []

    private init() {
        self.pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.lock.lock()
            self?.isOnWiFi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            self?.lock.unlock()
        }
        self.pathMonitor.start(queue: DispatchQueue.global(qos: .background))
    }

    public func setFullscreenPriorityActive(_ active: Bool) {
        self.lock.lock()
        self.isFullscreenPriorityActive = active
        if active {
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil
        }
        self.lock.unlock()
    }

    /// Call from ChatHistory scrolling/visible-entries observer with the next 1..4 upcoming videos.
    public func scheduleUpcomingVideos(
        postbox: Postbox,
        candidates: [(fileReference: FileMediaReference, userLocation: MediaResourceUserLocation)],
        isScrollingFast: Bool = false
    ) {
        let cfg = TurboVideoConfigStore.shared.current
        guard cfg.isEnabled && cfg.enableChannelPrefetch && !isScrollingFast else {
            return
        }

        self.lock.lock()
        if self.isFullscreenPriorityActive {
            self.lock.unlock()
            return
        }
        self.debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.executePrefetch(postbox: postbox, candidates: candidates)
        }
        self.debounceWorkItem = work
        self.lock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func executePrefetch(
        postbox: Postbox,
        candidates: [(fileReference: FileMediaReference, userLocation: MediaResourceUserLocation)]
    ) {
        let cfg = TurboVideoConfigStore.shared.current
        let descriptors = candidates.prefix(4).compactMap {
            TurboMediaDescriptor.from(fileReference: $0.fileReference, userLocation: $0.userLocation)
        }
        guard !descriptors.isEmpty else { return }

        let keys = descriptors.map(\.mediaKey)
        self.lock.lock()
        if keys == self.lastPrefetchedKeys || self.isFullscreenPriorityActive {
            self.lock.unlock()
            return
        }
        self.lastPrefetchedKeys = keys
        let onWiFi = self.isOnWiFi
        self.lock.unlock()

        // 1. Push non-secret cloud descriptors to Korea VPS for L3 SSD pre-warming
        let vpsItems: [[String: Any]] = descriptors.compactMap { desc in
            guard !desc.isSecretOrPrivate,
                  let dc = desc.dcId,
                  let doc = desc.docId,
                  let hash = desc.accessHash else {
                return nil
            }
            var item: [String: Any] = [
                "dc_id": dc,
                "doc_id": doc,
                "access_hash": hash,
                "size": desc.totalSize,
                "mime": desc.mimeType,
                "name": desc.fileName,
            ]
            if let ref = desc.fileReferenceData, !ref.isEmpty {
                item["file_ref"] = ref.base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
            }
            return item
        }
        if !vpsItems.isEmpty {
            TurboEdgeHTTPClient.shared.postJSON(
                path: "/api/v1/prefetch",
                payload: [
                    "replace_existing": true,
                    "items": vpsItems,
                ]
            )
        }

        // 2. Warm top 2 videos directly into iOS L2 SSD cache (conservative when VPS is off)
        let edgeReady = TurboVideoConfigStore.shared.isEdgeConfigured
        let headBytes: Int64 = edgeReady ? (onWiFi ? 6 * 1024 * 1024 : 3 * 1024 * 1024) : 2 * 1024 * 1024
        let fullMaxBytes: Int64 = (edgeReady && onWiFi && cfg.enableWifiFullPreload) ? 32 * 1024 * 1024 : 0

        for desc in descriptors.prefix(2) {
            self.lock.lock()
            let blocked = self.isFullscreenPriorityActive
            self.lock.unlock()
            if blocked { break }

            let upstream = TurboHybridUpstream(postbox: postbox, descriptor: desc)
            let entry = TurboSparseCacheManager.shared.entry(
                mediaKey: desc.mediaKey,
                totalSize: desc.totalSize,
                mimeType: desc.mimeType,
                upstream: upstream
            )
            if !entry.isFullyCached {
                entry.smartWarmup(headBytes: headBytes, fullMaxBytes: fullMaxBytes)
            }
        }
    }
}

/// Phase 3 Hardware Decoder & Bandwidth Quota Controller for inline muted chat videos.
/// Prevents 5+ simultaneous chat-bubble videos from starving VideoToolbox or stealing bandwidth from fullscreen playback.
public final class TurboInlineQuotaManager {
    public static let shared = TurboInlineQuotaManager()

    private final class Slot {
        weak var owner: AnyObject?
        let pauseHandler: () -> Void
        let registeredAt: CFAbsoluteTime

        init(owner: AnyObject, pauseHandler: @escaping () -> Void) {
            self.owner = owner
            self.pauseHandler = pauseHandler
            self.registeredAt = CFAbsoluteTimeGetCurrent()
        }
    }

    private let lock = NSLock()
    private var activeInlineSlots: [ObjectIdentifier: Slot] = [:]
    private var activeFullscreenCount: Int = 0

    private init() {}

    public func beginFullscreenSession() {
        var toPause: [() -> Void] = []
        self.lock.lock()
        self.activeFullscreenCount += 1
        for slot in self.activeInlineSlots.values {
            toPause.append(slot.pauseHandler)
        }
        self.activeInlineSlots.removeAll()
        self.lock.unlock()

        TurboChannelPrefetcher.shared.setFullscreenPriorityActive(true)
        DispatchQueue.main.async {
            for fn in toPause { fn() }
        }
    }

    public func endFullscreenSession() {
        self.lock.lock()
        self.activeFullscreenCount = max(0, self.activeFullscreenCount - 1)
        let stillFullscreen = self.activeFullscreenCount > 0
        self.lock.unlock()
        if !stillFullscreen {
            TurboChannelPrefetcher.shared.setFullscreenPriorityActive(false)
        }
    }

    public func acquireInlineSlot(owner: AnyObject, pauseHandler: @escaping () -> Void) -> Bool {
        let maxSlots = TurboVideoConfigStore.shared.current.inlineAutoplayMaxDecoders
        var evicted: [() -> Void] = []

        self.lock.lock()
        if self.activeFullscreenCount > 0 {
            self.lock.unlock()
            return false
        }
        self.activeInlineSlots = self.activeInlineSlots.filter { $0.value.owner != nil }

        let key = ObjectIdentifier(owner)
        self.activeInlineSlots[key] = Slot(owner: owner, pauseHandler: pauseHandler)

        while self.activeInlineSlots.count > maxSlots {
            if let oldest = self.activeInlineSlots.min(by: { $0.value.registeredAt < $1.value.registeredAt }),
               oldest.key != key {
                evicted.append(oldest.value.pauseHandler)
                self.activeInlineSlots.removeValue(forKey: oldest.key)
            } else {
                break
            }
        }
        self.lock.unlock()

        if !evicted.isEmpty {
            DispatchQueue.main.async {
                for fn in evicted { fn() }
            }
        }
        return true
    }

    public func releaseInlineSlot(owner: AnyObject) {
        self.lock.lock()
        self.activeInlineSlots.removeValue(forKey: ObjectIdentifier(owner))
        self.lock.unlock()
    }
}
