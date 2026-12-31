import Foundation
import UIKit
import AVFoundation
import VideoToolbox

#if TURBO_ENABLE_KSPLAYER
import KSPlayer
#endif

public enum TurboEngineChoice: String {
    case avPlayerHardware = "AVPlayer-HW"
    case ksPlayerExotic = "KSPlayer-Metal"
    case stockFallback = "Stock-ChunkPlayer"
}

/// Decides the optimal rendering engine for each video based on container, codec,
/// VideoToolbox hardware capabilities, and whether Korea VPS FastStart Remux is available.
public enum TurboCodecRouter {
    public static func selectEngine(descriptor: TurboMediaDescriptor, edgeRemuxAvailable: Bool) -> TurboEngineChoice {
        let lowerMime = descriptor.mimeType.lowercased()
        let lowerName = descriptor.fileName.lowercased()
        let lowerCodec = (descriptor.videoCodec ?? "").lowercased()

        // Explicit AV1 hardware check (A17 Pro / M3+ support hardware AV1 in AVPlayer)
        if lowerCodec == "av1" || lowerCodec == "av01" {
            if Self.isHardwareAV1Supported() {
                return .avPlayerHardware
            }
            return Self.exoticFallbackChoice()
        }

        // VP8 / VP9 / WebM are not natively supported by AVPlayer
        if lowerCodec == "vp9" || lowerCodec == "vp8" || lowerMime.contains("webm") || lowerName.hasSuffix(".webm") {
            return Self.exoticFallbackChoice()
        }

        // MKV / FLV: if Korea VPS edge remux is active and codec is H.264/HEVC, AVPlayer plays the remuxed MP4 directly!
        let isExoticContainer = lowerMime.contains("matroska") || lowerName.hasSuffix(".mkv") || lowerMime.contains("flv") || lowerName.hasSuffix(".flv")
        if isExoticContainer {
            if edgeRemuxAvailable && !descriptor.isSecretOrPrivate && (lowerCodec.isEmpty || lowerCodec == "h264" || lowerCodec == "avc" || lowerCodec == "h265" || lowerCodec == "hevc") {
                return .avPlayerHardware
            }
            return Self.exoticFallbackChoice()
        }

        // Standard MP4 / MOV / M4V / H.264 / HEVC -> always Apple native AVPlayer hardware pipeline
        return .avPlayerHardware
    }

    public static func isHardwareAV1Supported() -> Bool {
        if #available(iOS 17.0, *) {
            return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        }
        return false
    }

    private static func exoticFallbackChoice() -> TurboEngineChoice {
        #if TURBO_ENABLE_KSPLAYER
        return .ksPlayerExotic
        #else
        return .stockFallback
        #endif
    }
}

/// Optional KSPlayer Metal wrapper compiled in when `-DTURBO_ENABLE_KSPLAYER` is enabled.
/// Provides zero-copy Metal rendering for offline MKV / VP9 / WebM / software AV1 videos
/// while reading directly from our localhost TurboLocalProxyServer URL!
public protocol TurboExoticPlayerDelegate: AnyObject {
    func exoticPlayerDidUpdateTime(_ currentTime: Double, duration: Double, bufferedAhead: Double)
    func exoticPlayerDidChangeBuffering(_ isBuffering: Bool)
    func exoticPlayerDidRenderFirstFrame()
    func exoticPlayerDidFinish()
}

#if TURBO_ENABLE_KSPLAYER
public final class TurboKSPlayerHostView: UIView, MediaPlayerDelegate {
    public weak var delegate: TurboExoticPlayerDelegate?
    private let playerLayer: KSPlayerLayer
    private var didRenderFirst = false

    public init(url: URL, muted: Bool, rate: Float) {
        let options = KSOptions()
        options.isAutoPlay = false
        options.hardwareDecode = true
        options.asynchronousDecompression = true
        options.preferredForwardBufferDuration = 12.0
        options.maxBufferDuration = 45.0
        options.isSecondOpen = true
        options.isAccurateSeek = true
        self.playerLayer = KSPlayerLayer(url: url, options: options)
        super.init(frame: .zero)
        self.playerLayer.delegate = self
        self.playerLayer.player.isMuted = muted
        self.playerLayer.player.playbackRate = rate
        self.addSubview(self.playerLayer.player.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func layoutSubviews() {
        super.layoutSubviews()
        self.playerLayer.player.view.frame = self.bounds
    }

    public func play() { self.playerLayer.play() }
    public func pause() { self.playerLayer.pause() }
    public func seek(to seconds: Double) { self.playerLayer.seek(time: seconds, autoPlay: true) { _ in } }
    public func setMuted(_ muted: Bool) { self.playerLayer.player.isMuted = muted }
    public func setRate(_ rate: Float) { self.playerLayer.player.playbackRate = rate }
    public func shutdown() { self.playerLayer.resetPlayer() }

    public func player(layer: KSPlayerLayer, state: KSPlayerState) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch state {
            case .readyToPlay, .bufferFinished:
                if !self.didRenderFirst {
                    self.didRenderFirst = true
                    self.delegate?.exoticPlayerDidRenderFirstFrame()
                }
                self.delegate?.exoticPlayerDidChangeBuffering(false)
            case .buffering:
                self.delegate?.exoticPlayerDidChangeBuffering(true)
            case .playedToTheEnd:
                self.delegate?.exoticPlayerDidFinish()
            default:
                break
            }
        }
    }

    public func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        let playable = layer.player.playableTime
        let ahead = max(0.0, playable - currentTime)
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.exoticPlayerDidUpdateTime(currentTime, duration: totalTime, bufferedAhead: ahead)
        }
    }

    public func player(layer: KSPlayerLayer, finish error: Error?) {}
    public func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {}
}
#endif
