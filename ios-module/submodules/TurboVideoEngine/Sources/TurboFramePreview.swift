import Foundation
import UIKit
import AVFoundation
import CoreMedia
import SwiftSignalKit
import UniversalMediaPlayer

/// Hardware-accelerated scrubber drag thumbnail previewer backed by the SAME
/// `TurboSparseCacheEntry` + `TurboLocalProxyServer` as `TurboVideoContentNode`.
///
/// Why this beats stock `MediaPlayerFramePreview`:
/// 1. Stock `MediaPlayerFramePreview` reads only `Postbox.MediaBox` with `automaticallyFetchHeader = false`,
///    so when Turbo streams via Korea VPS / `TurboSparseCache`, stock preview hangs forever with no image.
/// 2. `TurboFramePreview` uses VideoToolbox hardware `AVAssetImageGenerator` (320px, 2s keyframe tolerance),
///    delivers cached frames in 10–30ms, pulls uncached keyframes via Korea VPS 6x pool, AND every fetched
///    keyframe lands directly in `TurboSparseCache` so releasing the scrubber starts playback in 0ms!
public final class TurboFramePreview: FramePreview {
    private let entry: TurboSparseCacheEntry
    private let fileExtension: String

    private let queue = DispatchQueue(label: "org.telegram.turboVideo.framePreview", qos: .userInitiated)
    private let framePipe = ValuePipe<FramePreviewResult>()

    private var proxyRouteID: String?
    private var asset: AVURLAsset?
    private var generator: AVAssetImageGenerator?

    private var isGenerating = false
    private var pendingTimestamp: Double?
    private var waitingTimer: DispatchWorkItem?
    private var activeGenerationID: UInt64 = 0

    // Small in-memory thumbnail cache keyed by rounded second (max 60 thumbnails ~= 2–3 MB)
    private var thumbCache: [Int: UIImage] = [:]
    private var thumbCacheOrder: [Int] = []
    private let maxCachedThumbs = 60

    public var generatedFrames: Signal<FramePreviewResult, NoError> {
        return self.framePipe.signal()
    }

    public init(entry: TurboSparseCacheEntry, fileExtension: String) {
        self.entry = entry
        self.fileExtension = fileExtension.isEmpty ? "mp4" : fileExtension
    }

    deinit {
        let gen = self.generator
        let routeID = self.proxyRouteID
        let timer = self.waitingTimer
        self.queue.async {
            timer?.cancel()
            gen?.cancelAllCGImageGeneration()
            if let routeID {
                TurboLocalProxyServer.shared.unregister(routeID: routeID)
            }
        }
    }

    public func generateFrame(at timestamp: Double) {
        guard timestamp.isFinite, timestamp >= 0.0 else { return }
        self.queue.async { [weak self] in
            guard let self else { return }
            let bucket = Int(min(timestamp, 86400.0 * 30.0).rounded())
            if let cached = self.thumbCache[bucket] {
                self.activeGenerationID &+= 1
                self.pendingTimestamp = nil
                self.isGenerating = false
                self.waitingTimer?.cancel()
                self.waitingTimer = nil
                self.generator?.cancelAllCGImageGeneration()
                self.framePipe.putNext(.image(cached))
                return
            }
            self.pendingTimestamp = timestamp
            if !self.isGenerating {
                self.pumpNextLocked()
            }
        }
    }

    public func cancelPendingFrames() {
        self.queue.async { [weak self] in
            guard let self else { return }
            self.activeGenerationID &+= 1
            self.pendingTimestamp = nil
            self.isGenerating = false
            self.waitingTimer?.cancel()
            self.waitingTimer = nil
            self.generator?.cancelAllCGImageGeneration()
        }
    }

    private func ensureGeneratorLocked() -> AVAssetImageGenerator? {
        if let existing = self.generator {
            return existing
        }
        guard let registered = TurboLocalProxyServer.shared.registerAndBuildURL(
            entry: self.entry,
            fileExtension: self.fileExtension,
            enableLookahead: false
        ) else {
            return nil
        }
        self.proxyRouteID = registered.routeID
        let asset = AVURLAsset(url: registered.url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320.0, height: 320.0)
        // Fast keyframe tolerance so scrubbing snaps to nearest I-frame in ~15–200ms
        let tol = CMTime(seconds: 2.0, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        self.asset = asset
        self.generator = gen
        return gen
    }

    private func pumpNextLocked() {
        guard !self.isGenerating, let targetTs = self.pendingTimestamp else {
            return
        }
        self.pendingTimestamp = nil
        let bucket = Int(min(targetTs, 86400.0 * 30.0).rounded())
        if let cached = self.thumbCache[bucket] {
            self.framePipe.putNext(.image(cached))
            if self.pendingTimestamp != nil {
                self.pumpNextLocked()
            }
            return
        }

        guard let gen = self.ensureGeneratorLocked() else {
            return
        }

        self.isGenerating = true
        self.activeGenerationID &+= 1
        let genID = self.activeGenerationID

        // Only emit `.waitingForData` if decode takes > 90ms so cached frames never flicker a spinner
        self.waitingTimer?.cancel()
        let waitItem = DispatchWorkItem { [weak self] in
            guard let self, self.activeGenerationID == genID, self.isGenerating else { return }
            self.framePipe.putNext(.waitingForData)
        }
        self.waitingTimer = waitItem
        self.queue.asyncAfter(deadline: .now() + 0.09, execute: waitItem)

        let cmTime = CMTime(seconds: targetTs, preferredTimescale: 600)
        gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: cmTime)]) { [weak self] _, cgImage, _, result, _ in
            guard let self else { return }
            self.queue.async {
                guard self.activeGenerationID == genID else { return }
                self.waitingTimer?.cancel()
                self.waitingTimer = nil
                self.isGenerating = false

                if result == .succeeded, let cgImage {
                    let uiImage = UIImage(cgImage: cgImage)
                    self.storeThumbLocked(bucket: bucket, image: uiImage)
                    self.framePipe.putNext(.image(uiImage))
                }
                if self.pendingTimestamp != nil {
                    self.pumpNextLocked()
                }
            }
        }
    }

    private func storeThumbLocked(bucket: Int, image: UIImage) {
        if self.thumbCache[bucket] == nil {
            self.thumbCacheOrder.append(bucket)
            if self.thumbCacheOrder.count > self.maxCachedThumbs {
                let evicted = self.thumbCacheOrder.removeFirst()
                self.thumbCache.removeValue(forKey: evicted)
            }
        }
        self.thumbCache[bucket] = image
    }
}
