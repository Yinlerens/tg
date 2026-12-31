import Foundation
import UIKit
import AVFoundation
import AVKit
import CoreMedia
import AsyncDisplayKit
import Display
import SwiftSignalKit
import Postbox
import TelegramCore
import TelegramAudio
import UniversalMediaPlayer
import AccountContext
import PhotoResources
import UIKitRuntimeUtils
import RangeSet

private final class TurboPlayerLayerHostNode: ASDisplayNode {
    let avPlayerLayer: AVPlayerLayer

    init(player: AVPlayer, captureProtected: Bool) {
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.clear.cgColor
        if captureProtected {
            setLayerDisableScreenshots(layer, true)
        }
        self.avPlayerLayer = layer
        super.init()
        self.backgroundColor = .clear
        self.setLayerBlock {
            return layer
        }
    }
}

/// Drop-in high-performance replacement for NativeVideoContentNode / HLSVideoNativeContentNode.
/// Uses L1 RAM + L2 Sparse Disk Cache (0ms Main Thread init) -> 100% Non-Blocking BSD 127.0.0.1 Proxy
/// -> AVPlayer (Hardware HW / HDR / ProMotion / Lazy Native PiP),
/// with optional KSPlayer fallback for offline exotic containers/codecs and circuit-breaking Korea VPS + Local MTProto upstream.
public final class TurboVideoContentNode: ASDisplayNode, UniversalVideoContentNode, AVPictureInPictureControllerDelegate {
    private let context: AccountContext
    private let postbox: Postbox
    private let audioSessionManager: ManagedAudioSession
    private let descriptor: TurboMediaDescriptor
    private let loopVideo: Bool
    private let captureProtected: Bool
    private let hasSentFramesCallback: (() -> Void)?

    private let upstream: TurboHybridUpstream
    private let cacheEntry: TurboSparseCacheEntry
    private let telemetry: TurboTelemetryTracker
    private let hysteresis = TurboHysteresisController()

    private let imageNode = TransformImageNode()
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var playerLayerNode: TurboPlayerLayerHostNode?
    #if TURBO_ENABLE_KSPLAYER
    private var ksHostView: TurboKSPlayerHostView?
    private var ksWrapperNode: ASDisplayNode?
    #endif
    private let debugHUDNode = TurboDebugHUDNode()

    private var pipController: AVPictureInPictureController?
    private let _isNativePiPActive = ValuePromise<Bool>(false, ignoreRepeated: true)
    public var isNativePictureInPictureActive: Signal<Bool, NoError> {
        return self._isNativePiPActive.get()
    }

    private let _ready = Promise<Void>()
    public var ready: Signal<Void, NoError> {
        return self._ready.get()
    }

    private var statusValue: MediaPlayerStatus
    private let _status = ValuePromise<MediaPlayerStatus>()
    public var status: Signal<MediaPlayerStatus, NoError> {
        return self._status.get()
    }

    private let _bufferingStatus = Promise<(RangeSet<Int64>, Int64)?>()
    public var bufferingStatus: Signal<(RangeSet<Int64>, Int64)?, NoError> {
        return self._bufferingStatus.get()
    }

    private let playbackCompletedListeners = Bag<() -> Void>()
    private let audioSessionDisposable = MetaDisposable()
    private var hasAudioSession = false
    private var isActivatingAudioSession = false

    private var intrinsicDimensions: CGSize
    private var validLayoutSize: CGSize = .zero
    private var lastThumbLayoutSize: CGSize = .zero
    private var isGalleryMode: Bool
    private var desiredPlaying: Bool = false
    private var isSoundEnabled: Bool
    private var isSoundMuted: Bool
    private var isAmbientSound: Bool
    private var mixWithOthers: Bool
    private var baseRate: Double
    private var seekId: Int = 0
    private var isSeekInFlight: Bool = false
    private var seekSequence: UInt64 = 0
    private var didDisplayFirstFrame: Bool = false
    private var didKickImmediatePlayback: Bool = false
    private var didTriggerFullWarmup: Bool = false
    private var pendingStartTimestamp: Double?
    private var actionAtEnd: MediaPlayerPlayOnceWithSoundActionAtEnd = .stop
    private var currentTimestamp: Double = 0.0
    private var currentDuration: Double
    private var proxyRouteID: String
    private var localProxyURL: URL?
    private var lastErrorNote: String?

    private var periodicTimeObserver: Any?
    private var itemStatusObs: NSKeyValueObservation?
    private var itemLoadedRangesObs: NSKeyValueObservation?
    private var playerTimeControlObs: NSKeyValueObservation?
    private var layerReadyForDisplayObs: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var stalledObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var hudTimer: Foundation.Timer?
    private var isHoldingFullscreenQuota = false

    public init?(
        context: AccountContext,
        postbox: Postbox,
        audioSessionManager: ManagedAudioSession,
        descriptor: TurboMediaDescriptor,
        imageReference: ImageMediaReference?,
        previewSourceFileReference: FileMediaReference?,
        loopVideo: Bool,
        enableSound: Bool,
        soundMuted: Bool,
        beginWithAmbientSound: Bool,
        mixWithOthers: Bool,
        baseRate: Double,
        startTimestamp: Double?,
        onlyFullSizeThumbnail: Bool,
        useLargeThumbnail: Bool,
        autoFetchFullSizeThumbnail: Bool,
        captureProtected: Bool,
        displayImage: Bool,
        engineChoice: TurboEngineChoice,
        hasSentFramesToDisplay: (() -> Void)?
    ) {
        let telemetry = TurboTelemetryTracker(
            engineName: engineChoice.rawValue,
            fileSize: descriptor.totalSize,
            duration: descriptor.duration
        )
        let upstream = TurboHybridUpstream(postbox: postbox, descriptor: descriptor)
        // Zero blocking filesystem I/O on Main Thread (<0.01ms)
        let cacheEntry = TurboSparseCacheManager.shared.entry(
            mediaKey: descriptor.mediaKey,
            totalSize: descriptor.totalSize,
            mimeType: descriptor.mimeType,
            upstream: upstream,
            telemetry: telemetry
        )

        let ext = (descriptor.fileName as NSString).pathExtension.isEmpty
            ? "mp4"
            : (descriptor.fileName as NSString).pathExtension
        guard let registered = TurboLocalProxyServer.shared.registerAndBuildURL(entry: cacheEntry, fileExtension: ext) else {
            return nil
        }

        self.context = context
        self.postbox = postbox
        self.audioSessionManager = audioSessionManager
        self.descriptor = descriptor
        self.loopVideo = loopVideo
        self.captureProtected = captureProtected
        self.hasSentFramesCallback = hasSentFramesToDisplay

        self.upstream = upstream
        self.cacheEntry = cacheEntry
        self.telemetry = telemetry
        self.proxyRouteID = registered.routeID
        self.localProxyURL = registered.url

        self.isGalleryMode = enableSound
        self.isSoundEnabled = enableSound
        self.isSoundMuted = soundMuted
        self.isAmbientSound = beginWithAmbientSound
        self.mixWithOthers = mixWithOthers
        self.baseRate = baseRate > 0.0 ? baseRate : 1.0
        self.currentDuration = max(0.0, descriptor.duration)
        self.pendingStartTimestamp = (startTimestamp ?? 0.0) > 0.0 ? startTimestamp : nil

        // Match NativeVideoContent.swift vertical/horizontal thumbnail orientation normalization
        var dims = descriptor.fileReference.media.dimensions?.cgSize ?? CGSize(width: 1280.0, height: 720.0)
        if let thumbnail = descriptor.fileReference.media.previewRepresentations.first {
            let dimensionsVertical = dims.width < dims.height
            let thumbnailVertical = thumbnail.dimensions.width < thumbnail.dimensions.height
            if dimensionsVertical != thumbnailVertical {
                dims = CGSize(width: dims.height, height: dims.width)
            }
        }
        self.intrinsicDimensions = dims

        self.statusValue = MediaPlayerStatus(
            generationTimestamp: CACurrentMediaTime(),
            duration: self.currentDuration,
            dimensions: dims,
            timestamp: startTimestamp ?? 0.0,
            baseRate: self.baseRate,
            seekId: 0,
            status: .buffering(initial: true, whilePlaying: false, progress: 0.0, display: true),
            soundEnabled: enableSound && !soundMuted
        )

        super.init()

        if displayImage {
            if captureProtected {
                setLayerDisableScreenshots(self.imageNode.layer, true)
            }
            self.imageNode.setSignal(
                internalMediaGridMessageVideo(
                    postbox: postbox,
                    userLocation: descriptor.userLocation,
                    videoReference: descriptor.fileReference,
                    previewSourceFileReference: previewSourceFileReference,
                    imageReference: imageReference,
                    onlyFullSize: onlyFullSizeThumbnail,
                    useLargeThumbnail: useLargeThumbnail,
                    autoFetchFullSizeThumbnail: autoFetchFullSizeThumbnail
                ) |> map { _, getData in getData }
            )
            self.imageNode.imageUpdated = { [weak self] _ in
                self?._ready.set(.single(Void()))
            }
            self.addSubnode(self.imageNode)
        } else {
            self._ready.set(.single(Void()))
        }

        // Bind L2 sparse disk range map directly to Telegram's native scrubber buffer bar
        let totalSize = descriptor.totalSize
        self._bufferingStatus.set(
            cacheEntry.cachedRangesSignal |> map { ranges in
                return (ranges, totalSize)
            }
        )
        self._status.set(self.statusValue)

        // Only launch aggressive warmup immediately when created directly with sound (fullscreen Gallery);
        // muted inline chat bubbles wait until play() so scrolling channels doesn't flood network/CPU.
        if enableSound {
            self.triggerWarmup(fullscreen: true)
        }

        #if TURBO_ENABLE_KSPLAYER
        if engineChoice == .ksPlayerExotic {
            self.setupKSPlayer(url: registered.url)
        } else {
            self.setupAVPlayer(url: registered.url)
        }
        #else
        self.setupAVPlayer(url: registered.url)
        #endif

        self.debugHUDNode.isHidden = true
        self.addSubnode(self.debugHUDNode)

        self.foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleForegroundRecovery()
        }

        self.startHUDRefreshTimer()
    }

    deinit {
        let timer = self.hudTimer
        let player = self.player
        let timeObs = self.periodicTimeObserver
        let routeID = self.proxyRouteID
        let holdingQuota = self.isHoldingFullscreenQuota

        self.hysteresis.cancelPendingSeek()
        if holdingQuota {
            TurboInlineQuotaManager.shared.endFullscreenSession()
        }
        if let endObserver = self.endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let stalledObserver = self.stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
        }
        if let fg = self.foregroundObserver {
            NotificationCenter.default.removeObserver(fg)
        }
        self.itemStatusObs?.invalidate()
        self.itemLoadedRangesObs?.invalidate()
        self.playerTimeControlObs?.invalidate()
        self.layerReadyForDisplayObs?.invalidate()
        self.audioSessionDisposable.dispose()
        #if TURBO_ENABLE_KSPLAYER
        self.ksHostView?.shutdown()
        #endif
        TurboLocalProxyServer.shared.unregister(routeID: routeID)

        let cleanupMain: () -> Void = {
            timer?.invalidate()
            if let obs = timeObs {
                player?.removeTimeObserver(obs)
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
        }
        if Thread.isMainThread {
            cleanupMain()
        } else {
            DispatchQueue.main.async(execute: cleanupMain)
        }
    }

    // MARK: - AVPlayer Pipeline Setup

    private func setupAVPlayer(url: URL) {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12.0

        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .none
        player.isMuted = !self.isSoundEnabled || self.isSoundMuted

        // Keep playerLayerNode visible (clear bg over imageNode) so CoreAnimation composites frames
        // immediately and triggers isReadyForDisplay. Never create AVPictureInPictureController in init()!
        let hostNode = TurboPlayerLayerHostNode(player: player, captureProtected: self.captureProtected)
        hostNode.isHidden = false
        self.addSubnode(hostNode)

        self.player = player
        self.playerItem = item
        self.playerLayerNode = hostNode

        self.layerReadyForDisplayObs = hostNode.avPlayerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            guard let self, layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                self.markFirstFrameReady()
            }
        }

        self.playerTimeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.syncPublishedStatus()
            }
        }

        self.attachItemObservers(item: item)

        self.periodicTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 15, timescale: 100),
            queue: .main
        ) { [weak self] time in
            guard let self, !self.isSeekInFlight else { return }
            let sec = CMTimeGetSeconds(time)
            if sec.isFinite && sec >= 0.0 {
                self.currentTimestamp = sec
                if sec > 0.05 && !self.didDisplayFirstFrame {
                    self.markFirstFrameReady()
                }
            }
            self.syncPublishedStatus()
        }
    }

    private func attachItemObservers(item: AVPlayerItem) {
        self.itemStatusObs?.invalidate()
        self.itemLoadedRangesObs?.invalidate()
        if let endObserver = self.endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let stalledObserver = self.stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
            self.stalledObserver = nil
        }

        self.itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                guard self.playerItem === observedItem else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let dur = CMTimeGetSeconds(observedItem.duration)
                    if dur.isFinite && dur > 0.0 {
                        self.currentDuration = dur
                    }
                    self.lastErrorNote = nil
                    if let start = self.pendingStartTimestamp, start > 0.0 {
                        self.pendingStartTimestamp = nil
                        self.performImmediateSeek(to: start)
                    } else {
                        self.syncAVPlayerRate()
                    }
                case .failed:
                    self.lastErrorNote = observedItem.error?.localizedDescription ?? "AVPlayerItem failed"
                    self.syncPublishedStatus()
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        self.itemLoadedRangesObs = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.kickImmediatePlaybackIfReady()
                self.syncPublishedStatus()
            }
        }

        self.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.handlePlaybackReachedEnd()
        }

        self.stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.telemetry.recordRebuffer()
            self.syncPublishedStatus()
        }
    }

    private func triggerWarmup(fullscreen: Bool) {
        if fullscreen {
            guard !self.didTriggerFullWarmup else { return }
            self.didTriggerFullWarmup = true
            let fullMax: Int64 = (TurboVideoConfigStore.shared.isEdgeConfigured && TurboVideoConfigStore.shared.current.enableWifiFullPreload)
                ? 64 * 1024 * 1024
                : 12 * 1024 * 1024
            self.cacheEntry.smartWarmup(headBytes: 6 * 1024 * 1024, fullMaxBytes: fullMax)
        } else {
            self.cacheEntry.smartWarmup(headBytes: 2 * 1024 * 1024, fullMaxBytes: 4 * 1024 * 1024)
        }
    }

    #if TURBO_ENABLE_KSPLAYER
    private func setupKSPlayer(url: URL) {
        let host = TurboKSPlayerHostView(url: url, muted: !self.isSoundEnabled || self.isSoundMuted, rate: Float(self.baseRate))
        host.delegate = self
        let node = ASDisplayNode(viewBlock: { return host })
        self.addSubnode(node)
        self.ksHostView = host
        self.ksWrapperNode = node
    }
    #endif

    // MARK: - Playback State Synchronization

    private func computeBufferedAheadSeconds() -> Double {
        guard let item = self.playerItem else { return 0.0 }
        let now = self.currentTimestamp
        for val in item.loadedTimeRanges {
            let r = val.timeRangeValue
            let s = CMTimeGetSeconds(r.start)
            let e = s + CMTimeGetSeconds(r.duration)
            if now >= s - 0.25 && now <= e {
                return max(0.0, e - now)
            }
        }
        return 0.0
    }

    /// Cuts cold-start and post-seek TTFF by kicking out the very first decoded frame once >= 0.50s is ready,
    /// instead of waiting for AVPlayer's conservative 3-5s stall cushion, while keeping stall protection active.
    private func kickImmediatePlaybackIfReady() {
        guard self.desiredPlaying,
              !self.isSeekInFlight,
              !self.didKickImmediatePlayback,
              let p = self.player,
              let item = self.playerItem,
              item.status == .readyToPlay else {
            return
        }
        // Only kick when audio session is already active (or muted playback)
        if self.isSoundEnabled && !self.isSoundMuted && !self.hasAudioSession {
            return
        }
        let ahead = self.computeBufferedAheadSeconds()
        if ahead >= 0.50 || item.isPlaybackLikelyToKeepUp || self.cacheEntry.cachedPercent >= 95.0 {
            self.didKickImmediatePlayback = true
            let targetRate = Float(self.baseRate)
            if p.timeControlStatus != .playing {
                p.playImmediately(atRate: targetRate)
            }
        }
    }

    private func syncAVPlayerRate() {
        guard let p = self.player else { return }
        if self.desiredPlaying {
            let targetRate = Float(self.baseRate)
            if !self.didKickImmediatePlayback {
                self.kickImmediatePlaybackIfReady()
            }
            if p.timeControlStatus == .paused || p.rate == 0.0 {
                p.rate = targetRate
            }
        } else {
            if p.rate != 0.0 {
                p.pause()
            }
        }
        self.syncPublishedStatus()
    }

    private func syncPublishedStatus() {
        guard let p = self.player else { return }
        let playbackStatus: MediaPlayerPlaybackStatus
        if !self.desiredPlaying {
            playbackStatus = .paused
        } else {
            switch p.timeControlStatus {
            case .playing:
                self.telemetry.markSeekCompleted()
                playbackStatus = .playing
            case .waitingToPlayAtSpecifiedRate:
                let ahead = self.computeBufferedAheadSeconds()
                let progress = Float(max(0.0, min(0.95, ahead / 2.0)))
                playbackStatus = .buffering(
                    initial: !self.didDisplayFirstFrame,
                    whilePlaying: true,
                    progress: progress,
                    display: true
                )
            case .paused:
                // NEVER mutate player.rate inside a timeControlStatus KVO observer!
                playbackStatus = .buffering(
                    initial: !self.didDisplayFirstFrame,
                    whilePlaying: true,
                    progress: 0.0,
                    display: true
                )
            @unknown default:
                playbackStatus = .playing
            }
        }
        self.emitStatus(playbackStatus)
    }

    private func emitStatus(_ playbackStatus: MediaPlayerPlaybackStatus) {
        self.statusValue = MediaPlayerStatus(
            generationTimestamp: CACurrentMediaTime(),
            duration: self.currentDuration,
            dimensions: self.intrinsicDimensions,
            timestamp: self.currentTimestamp,
            baseRate: self.baseRate,
            seekId: self.seekId,
            status: playbackStatus,
            soundEnabled: self.isSoundEnabled && !self.isSoundMuted
        )
        self._status.set(self.statusValue)
    }

    private func markFirstFrameReady() {
        guard !self.didDisplayFirstFrame else { return }
        self.didDisplayFirstFrame = true
        self.telemetry.markFirstFrameDisplayed()
        self.hasSentFramesCallback?()
        self._ready.set(.single(Void()))
    }

    private func handlePlaybackReachedEnd() {
        let shouldLoop = self.loopVideo || self.actionAtEnd == .loop || self.actionAtEnd == .loopDisablingSound
        if self.actionAtEnd == .loopDisablingSound {
            self.setSoundEnabled(false)
        }
        if shouldLoop {
            self.performImmediateSeek(to: 0.0)
            self.player?.rate = Float(self.baseRate)
        } else {
            self.desiredPlaying = false
            self.player?.pause()
            self.emitStatus(.paused)
        }
        for listener in self.playbackCompletedListeners.copyItems() {
            listener()
        }
    }

    private func handleForegroundRecovery() {
        TurboLocalProxyServer.shared.ensureRunning()
        if let item = self.playerItem, item.status == .failed {
            let ext = (self.descriptor.fileName as NSString).pathExtension
            if let registered = TurboLocalProxyServer.shared.registerAndBuildURL(entry: self.cacheEntry, fileExtension: ext) {
                let oldRoute = self.proxyRouteID
                self.proxyRouteID = registered.routeID
                self.localProxyURL = registered.url
                TurboLocalProxyServer.shared.unregister(routeID: oldRoute)

                let resumeAt = self.currentTimestamp
                let newItem = AVPlayerItem(asset: AVURLAsset(url: registered.url))
                newItem.preferredForwardBufferDuration = 12.0
                self.playerItem = newItem
                self.didKickImmediatePlayback = false
                self.pendingStartTimestamp = resumeAt > 0.25 ? resumeAt : nil
                self.attachItemObservers(item: newItem)
                self.player?.replaceCurrentItem(with: newItem)
                if self.desiredPlaying {
                    self.player?.rate = Float(self.baseRate)
                }
            }
        }
    }

    private func shouldShowHUD() -> Bool {
        return TurboVideoConfigStore.shared.current.showDebugHUD
            && (self.isSoundEnabled || self.isGalleryMode)
            && self.validLayoutSize.width > 0.0
    }

    private func startHUDRefreshTimer() {
        self.hudTimer = Foundation.Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self else { return }
            let show = self.shouldShowHUD()
            self.debugHUDNode.isHidden = !show
            guard show else { return }

            // NEVER access playerItem.tracks on Main Thread!
            var dropped = 0
            if self.playerItem?.status == .readyToPlay,
               let event = self.playerItem?.accessLog()?.events.last {
                dropped = event.numberOfDroppedVideoFrames
            }
            let fps: Double = (self.player?.timeControlStatus == .playing) ? 60.0 : 0.0
            let statusNote: String
            if let err = self.lastErrorNote {
                statusNote = "ERR:\(err.prefix(24))"
            } else if !TurboVideoConfigStore.shared.isEdgeConfigured {
                statusNote = "\(self.cacheEntry.currentLayout.rawValue)(无VPS)"
            } else {
                statusNote = "\(self.cacheEntry.currentLayout.rawValue):\(TurboLocalProxyServer.shared.listeningPort)"
            }
            self.telemetry.updatePlaybackMetrics(
                bufferedAhead: self.computeBufferedAheadSeconds(),
                cachedPercent: self.cacheEntry.cachedPercent,
                fps: fps,
                droppedFrames: dropped,
                fastStartStatus: statusNote
            )
            self.debugHUDNode.update(snapshot: self.telemetry.currentSnapshot(), containerSize: self.validLayoutSize)
        }
    }

    private func performImmediateSeek(to timestamp: Double) {
        let clamped = max(0.0, min(self.currentDuration > 0.0 ? self.currentDuration : timestamp, timestamp))
        self.currentTimestamp = clamped
        self.isSeekInFlight = true
        self.seekSequence &+= 1
        let seq = self.seekSequence
        self.telemetry.markSeekStarted()

        // Cancel stale background prefetch immediately WITHOUT guessing a wrong linear byte offset!
        // AVPlayer uses its exact moov stco index to request the real keyframe byte offset within ~5ms,
        // and TurboSparseCache serves that demand read at highest priority and starts lookahead from there.
        self.cacheEntry.cancelPrefetchForSeek()

        // Keyframe-tolerant seek (2s tolerance matches stock Telegram AVSEEK_FLAG_BACKWARD) so AVPlayer
        // jumps straight to the nearest I-frame instead of downloading & decoding a 5–10s GOP!
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance = CMTime(seconds: 2.0, preferredTimescale: 600)
        if let player = self.player {
            player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
                DispatchQueue.main.async {
                    guard let self, self.seekSequence == seq else { return }
                    self.isSeekInFlight = false
                    self.didKickImmediatePlayback = false
                    if finished {
                        let sec = CMTimeGetSeconds(player.currentTime())
                        if sec.isFinite && sec >= 0.0 {
                            self.currentTimestamp = sec
                        }
                    }
                    self.telemetry.markSeekCompleted()
                    self.syncAVPlayerRate()
                }
            }
        } else {
            self.isSeekInFlight = false
        }
        #if TURBO_ENABLE_KSPLAYER
        self.ksHostView?.seek(to: clamped)
        #endif
    }

    private func activateAudioSessionIfNeeded(then execute: @escaping () -> Void) {
        if !self.isSoundEnabled || self.isSoundMuted {
            execute()
            return
        }
        if self.hasAudioSession {
            execute()
            return
        }
        if self.isActivatingAudioSession {
            return
        }
        self.isActivatingAudioSession = true
        let sessionType: ManagedAudioSessionType = self.isAmbientSound
            ? .ambient
            : .play(mixWithOthers: self.mixWithOthers)
        self.audioSessionDisposable.set(
            self.audioSessionManager.push(
                audioSessionType: sessionType,
                activate: { [weak self] _ in
                    Queue.mainQueue().async {
                        guard let self else { return }
                        self.isActivatingAudioSession = false
                        self.hasAudioSession = true
                        execute()
                    }
                },
                deactivate: { [weak self] _ in
                    Queue.mainQueue().async {
                        guard let self else { return }
                        self.isActivatingAudioSession = false
                        self.hasAudioSession = false
                        self.pause()
                    }
                    return .complete()
                }
            )
        )
    }

    // MARK: - UniversalVideoContentNode Conformance

    public func updateLayout(size: CGSize, actualSize: CGSize, transition: ContainedViewLayoutTransition) {
        guard size.width > 0.0, size.height > 0.0 else { return }
        self.validLayoutSize = size
        if actualSize.width > 0.0 && size.width > actualSize.width * 1.25 {
            self.isGalleryMode = true
        }

        let bounds = CGRect(origin: .zero, size: size)
        transition.updateFrame(node: self.imageNode, frame: bounds)

        // CRITICAL: UniversalVideoGalleryItem passes size = 2.0 * videoDimensions (e.g. 3840x2160pt for 1080p,
        // 7680x4320pt for 4K!). Passing raw `size` into TransformImageArguments allocates a 300MB–1.2GB bitmap
        // at 3x Retina scale on Main Thread and freezes/OOMs the app! Always cap thumbnail bitmap to <= 480pt.
        let maxThumbEdge: CGFloat = 480.0
        let thumbScale = min(1.0, maxThumbEdge / max(size.width, size.height))
        let thumbSize = CGSize(
            width: max(1.0, floor(size.width * thumbScale)),
            height: max(1.0, floor(size.height * thumbScale))
        )
        if self.lastThumbLayoutSize != thumbSize {
            self.lastThumbLayoutSize = thumbSize
            let makeImageLayout = self.imageNode.asyncLayout()
            let applyImageLayout = makeImageLayout(
                TransformImageArguments(
                    corners: ImageCorners(),
                    imageSize: thumbSize,
                    boundingSize: thumbSize,
                    intrinsicInsets: UIEdgeInsets(),
                    emptyColor: .clear
                )
            )
            applyImageLayout()
        }

        if let playerLayerNode = self.playerLayerNode {
            // Match Telegram's PlatformVideoContent / HLSVideoNativeContentNode pattern:
            // keep CALayer bounds <= 640pt and match Gallery's 2x coordinate space via transformScale.
            let layerScale = max(1.0, max(size.width, size.height) / 640.0)
            let layerSize = CGSize(width: size.width / layerScale, height: size.height / layerScale)
            transition.updateBounds(node: playerLayerNode, bounds: CGRect(origin: .zero, size: layerSize))
            transition.updatePosition(node: playerLayerNode, position: CGPoint(x: size.width / 2.0, y: size.height / 2.0))
            transition.updateTransformScale(node: playerLayerNode, scale: layerScale)
        }
        #if TURBO_ENABLE_KSPLAYER
        if let ksNode = self.ksWrapperNode {
            transition.updateFrame(node: ksNode, frame: bounds)
        }
        #endif
        if self.shouldShowHUD() {
            self.debugHUDNode.isHidden = false
            self.debugHUDNode.update(snapshot: self.telemetry.currentSnapshot(), containerSize: size)
        } else {
            self.debugHUDNode.isHidden = true
        }
    }

    public func play() {
        assert(Queue.mainQueue().isCurrent())
        let isFullscreen = self.isSoundEnabled || self.isGalleryMode
        if isFullscreen {
            if !self.isHoldingFullscreenQuota {
                self.isHoldingFullscreenQuota = true
                TurboInlineQuotaManager.shared.beginFullscreenSession()
            }
            self.triggerWarmup(fullscreen: true)
        } else {
            let allowed = TurboInlineQuotaManager.shared.acquireInlineSlot(owner: self) { [weak self] in
                self?.pause()
            }
            guard allowed else {
                return
            }
            self.triggerWarmup(fullscreen: false)
        }

        self.desiredPlaying = true
        self.activateAudioSessionIfNeeded { [weak self] in
            guard let self, self.desiredPlaying else { return }
            self.syncAVPlayerRate()
            #if TURBO_ENABLE_KSPLAYER
            self.ksHostView?.play()
            #endif
        }
    }

    public func pause() {
        assert(Queue.mainQueue().isCurrent())
        self.desiredPlaying = false
        self.player?.pause()
        #if TURBO_ENABLE_KSPLAYER
        self.ksHostView?.pause()
        #endif
        if !self.isSoundEnabled {
            TurboInlineQuotaManager.shared.releaseInlineSlot(owner: self)
        }
        self.emitStatus(.paused)
    }

    public func togglePlayPause() {
        assert(Queue.mainQueue().isCurrent())
        if self.desiredPlaying {
            self.pause()
        } else {
            self.play()
        }
    }

    public func setSoundEnabled(_ value: Bool) {
        assert(Queue.mainQueue().isCurrent())
        self.isSoundEnabled = value
        self.player?.isMuted = !value || self.isSoundMuted
        #if TURBO_ENABLE_KSPLAYER
        self.ksHostView?.setMuted(!value || self.isSoundMuted)
        #endif
        if value {
            if self.desiredPlaying {
                self.activateAudioSessionIfNeeded { [weak self] in
                    self?.syncAVPlayerRate()
                }
            }
        } else {
            self.isActivatingAudioSession = false
            self.hasAudioSession = false
            self.audioSessionDisposable.set(nil)
            if self.desiredPlaying {
                self.syncAVPlayerRate()
            }
        }
        self.emitStatus(self.statusValue.status)
    }

    public func seek(_ timestamp: Double) {
        assert(Queue.mainQueue().isCurrent())
        self.seekId += 1
        self.isSeekInFlight = true
        self.currentTimestamp = timestamp
        self.emitStatus(.buffering(initial: false, whilePlaying: self.desiredPlaying, progress: 0.0, display: true))
        self.hysteresis.debounceSeek(delay: 0.05) { [weak self] in
            self?.performImmediateSeek(to: timestamp)
        }
    }

    public func playOnceWithSound(playAndRecord: Bool, seek: MediaPlayerSeek, actionAtEnd: MediaPlayerPlayOnceWithSoundActionAtEnd) {
        assert(Queue.mainQueue().isCurrent())
        _ = playAndRecord
        self.isGalleryMode = true
        self.actionAtEnd = actionAtEnd
        self.isSoundEnabled = true
        self.isSoundMuted = false
        self.player?.isMuted = false
        switch seek {
        case .start:
            // Do not issue a redundant seek(0) on a cold-starting player already at t=0
            if self.didDisplayFirstFrame || self.currentTimestamp >= 0.25 {
                self.performImmediateSeek(to: 0.0)
            }
        case let .timecode(ts):
            if self.playerItem?.status == .readyToPlay {
                self.performImmediateSeek(to: ts)
            } else {
                self.pendingStartTimestamp = ts
            }
        case .none, .automatic:
            break
        }
        self.play()
    }

    public func setSoundMuted(soundMuted: Bool) {
        assert(Queue.mainQueue().isCurrent())
        self.isSoundMuted = soundMuted
        self.player?.isMuted = !self.isSoundEnabled || soundMuted
        #if TURBO_ENABLE_KSPLAYER
        self.ksHostView?.setMuted(!self.isSoundEnabled || soundMuted)
        #endif
    }

    public func continueWithOverridingAmbientMode(isAmbient: Bool) {
        assert(Queue.mainQueue().isCurrent())
        self.isAmbientSound = isAmbient
        self.hasAudioSession = false
        self.isActivatingAudioSession = false
        if self.desiredPlaying {
            self.activateAudioSessionIfNeeded { [weak self] in
                self?.syncAVPlayerRate()
            }
        }
    }

    public func setForceAudioToSpeaker(_ forceAudioToSpeaker: Bool) {
        assert(Queue.mainQueue().isCurrent())
        _ = forceAudioToSpeaker
    }

    public func continuePlayingWithoutSound(actionAtEnd: MediaPlayerPlayOnceWithSoundActionAtEnd) {
        assert(Queue.mainQueue().isCurrent())
        self.isGalleryMode = false
        if self.isHoldingFullscreenQuota {
            self.isHoldingFullscreenQuota = false
            TurboInlineQuotaManager.shared.endFullscreenSession()
        }
        self.actionAtEnd = actionAtEnd
        self.setSoundEnabled(false)
        self.play()
    }

    public func setContinuePlayingWithoutSoundOnLostAudioSession(_ value: Bool) {
        assert(Queue.mainQueue().isCurrent())
        _ = value
    }

    public func setBaseRate(_ baseRate: Double) {
        assert(Queue.mainQueue().isCurrent())
        let clamped = max(0.25, min(3.0, baseRate))
        self.baseRate = clamped
        if self.desiredPlaying, let p = self.player, p.rate != 0.0 {
            p.rate = Float(clamped)
        }
        #if TURBO_ENABLE_KSPLAYER
        self.ksHostView?.setRate(Float(clamped))
        #endif
        self.emitStatus(self.statusValue.status)
    }

    public func setVideoQuality(_ videoQuality: UniversalVideoContentVideoQuality) {
        _ = videoQuality
    }

    public func videoQualityState() -> (current: Int, preferred: UniversalVideoContentVideoQuality, available: [Int])? {
        return nil
    }

    public func videoQualityStateSignal() -> Signal<(current: Int, preferred: UniversalVideoContentVideoQuality, available: [Int])?, NoError> {
        return .single(nil)
    }

    public func addPlaybackCompleted(_ f: @escaping () -> Void) -> Int {
        return self.playbackCompletedListeners.add(f)
    }

    public func removePlaybackCompleted(_ index: Int) {
        self.playbackCompletedListeners.remove(index)
    }

    public func fetchControl(_ control: UniversalVideoNodeFetchControl) {
        switch control {
        case .fetch:
            self.cacheEntry.prefetchWindow(fromOffset: 0, length: self.descriptor.totalSize)
        case .cancel:
            self.postbox.mediaBox.cancelInteractiveResourceFetch(self.descriptor.fileReference.media.resource)
        }
    }

    public func notifyPlaybackControlsHidden(_ hidden: Bool) {
        _ = hidden
    }

    public func setCanPlaybackWithoutHierarchy(_ canPlaybackWithoutHierarchy: Bool) {
        _ = canPlaybackWithoutHierarchy
    }

    // MARK: - Native iOS Picture-in-Picture (Lazily Created On Demand Only)

    public func enterNativePictureInPicture() -> Bool {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let hostNode = self.playerLayerNode,
              hostNode.isNodeLoaded else {
            return false
        }
        if self.pipController == nil {
            let pip = AVPictureInPictureController(playerLayer: hostNode.avPlayerLayer)
            pip?.delegate = self
            self.pipController = pip
        }
        guard let pip = self.pipController, pip.isPictureInPicturePossible else {
            return false
        }
        pip.startPictureInPicture()
        return true
    }

    public func exitNativePictureInPicture() {
        self.pipController?.stopPictureInPicture()
    }

    public func setNativePictureInPictureIsActive(_ value: Bool) {
        self.imageNode.isHidden = value
        self._isNativePiPActive.set(value)
    }

    public func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        self._isNativePiPActive.set(true)
    }

    public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        self._isNativePiPActive.set(false)
    }
}

#if TURBO_ENABLE_KSPLAYER
extension TurboVideoContentNode: TurboExoticPlayerDelegate {
    public func exoticPlayerDidUpdateTime(_ currentTime: Double, duration: Double, bufferedAhead: Double) {
        self.currentTimestamp = currentTime
        if duration > 0.0 { self.currentDuration = duration }
        self.telemetry.updatePlaybackMetrics(
            bufferedAhead: bufferedAhead,
            cachedPercent: self.cacheEntry.cachedPercent,
            fps: 0.0,
            droppedFrames: 0,
            fastStartStatus: "ks-metal"
        )
        self.emitStatus(self.desiredPlaying ? .playing : .paused)
    }

    public func exoticPlayerDidChangeBuffering(_ isBuffering: Bool) {
        if isBuffering {
            self.telemetry.recordRebuffer()
            self.emitStatus(.buffering(initial: !self.didDisplayFirstFrame, whilePlaying: self.desiredPlaying, progress: 0.0, display: true))
        } else {
            self.emitStatus(self.desiredPlaying ? .playing : .paused)
        }
    }

    public func exoticPlayerDidRenderFirstFrame() {
        self.markFirstFrameReady()
    }

    public func exoticPlayerDidFinish() {
        self.handlePlaybackReachedEnd()
    }
}
#endif
