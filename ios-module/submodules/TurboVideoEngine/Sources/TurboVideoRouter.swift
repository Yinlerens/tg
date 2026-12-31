import Foundation
import UIKit
import AsyncDisplayKit
import Postbox
import TelegramCore
import TelegramAudio
import UniversalMediaPlayer
import AccountContext

/// Ultra-thin entry point called from NativeVideoContent.makeContentNode and HLSVideoContent.makeContentNode.
/// Returns nil when Turbo Engine is disabled or media should fall back to stock Telegram playback.
public enum TurboVideoRouter {
    public static func makeContentNodeIfEligible(
        context: AccountContext,
        postbox: Postbox,
        audioSession: ManagedAudioSession,
        userLocation: MediaResourceUserLocation,
        fileReference: FileMediaReference,
        previewSourceFileReference: FileMediaReference? = nil,
        imageReference: ImageMediaReference? = nil,
        loopVideo: Bool,
        enableSound: Bool,
        soundMuted: Bool = false,
        beginWithAmbientSound: Bool = false,
        mixWithOthers: Bool = false,
        baseRate: Double = 1.0,
        startTimestamp: Double? = nil,
        onlyFullSizeThumbnail: Bool = false,
        useLargeThumbnail: Bool = false,
        autoFetchFullSizeThumbnail: Bool = false,
        captureProtected: Bool = false,
        isAudioVideoMessage: Bool = false,
        limitedFileRange: Range<Int64>? = nil,
        tempFilePath: String? = nil,
        displayImage: Bool = true,
        hasSentFramesToDisplay: (() -> Void)? = nil
    ) -> (UniversalVideoContentNode & ASDisplayNode)? {
        let cfg = TurboVideoConfigStore.shared.current
        guard cfg.isEnabled else {
            return nil
        }

        // Keep round instant video messages, animated stickers/GIFs, partial-range clips, and local unsent temp files on stock lightweight pipeline
        if isAudioVideoMessage || fileReference.media.isInstantVideo || fileReference.media.isAnimated || limitedFileRange != nil || tempFilePath != nil {
            return nil
        }

        guard let descriptor = TurboMediaDescriptor.from(
            fileReference: fileReference,
            userLocation: userLocation
        ) else {
            return nil
        }

        // Skip tiny clips (< 256 KiB) where stock local decoding is already instantaneous
        if descriptor.totalSize < 256 * 1024 {
            return nil
        }

        let engineChoice = TurboCodecRouter.selectEngine(
            descriptor: descriptor,
            edgeRemuxAvailable: TurboVideoConfigStore.shared.isEdgeConfigured
        )
        if engineChoice == .stockFallback {
            return nil
        }

        return TurboVideoContentNode(
            context: context,
            postbox: postbox,
            audioSessionManager: audioSession,
            descriptor: descriptor,
            imageReference: imageReference,
            previewSourceFileReference: previewSourceFileReference,
            loopVideo: loopVideo,
            enableSound: enableSound,
            soundMuted: soundMuted,
            beginWithAmbientSound: beginWithAmbientSound,
            mixWithOthers: mixWithOthers,
            baseRate: baseRate,
            startTimestamp: startTimestamp,
            onlyFullSizeThumbnail: onlyFullSizeThumbnail,
            useLargeThumbnail: useLargeThumbnail,
            autoFetchFullSizeThumbnail: autoFetchFullSizeThumbnail,
            captureProtected: captureProtected,
            displayImage: displayImage,
            engineChoice: engineChoice,
            hasSentFramesToDisplay: hasSentFramesToDisplay
        )
    }

    /// Creates a hardware-accelerated scrubber `FramePreview` sharing the exact same
    /// `TurboSparseCacheEntry` + Korea VPS pool as `TurboVideoContentNode`.
    public static func makeFramePreviewIfEligible(
        postbox: Postbox,
        userLocation: MediaResourceUserLocation,
        fileReference: FileMediaReference
    ) -> FramePreview? {
        let cfg = TurboVideoConfigStore.shared.current
        guard cfg.isEnabled else {
            return nil
        }
        if fileReference.media.isInstantVideo || fileReference.media.isAnimated {
            return nil
        }
        guard let descriptor = TurboMediaDescriptor.from(
            fileReference: fileReference,
            userLocation: userLocation
        ) else {
            return nil
        }
        if descriptor.totalSize < 256 * 1024 {
            return nil
        }
        let engineChoice = TurboCodecRouter.selectEngine(
            descriptor: descriptor,
            edgeRemuxAvailable: TurboVideoConfigStore.shared.isEdgeConfigured
        )
        guard engineChoice == .avPlayerHardware else {
            return nil
        }
        let upstream = TurboHybridUpstream(postbox: postbox, descriptor: descriptor)
        let entry = TurboSparseCacheManager.shared.entry(
            mediaKey: descriptor.mediaKey,
            totalSize: descriptor.totalSize,
            mimeType: descriptor.mimeType,
            upstream: upstream
        )
        let ext = (descriptor.fileName as NSString).pathExtension
        return TurboFramePreview(entry: entry, fileExtension: ext)
    }
}
