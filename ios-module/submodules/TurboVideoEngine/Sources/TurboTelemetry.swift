import Foundation
import UIKit
import QuartzCore
import AsyncDisplayKit
import Display

public enum TurboDataRoute: String {
    case l1RAM = "L1-RAM"
    case l2Disk = "L2-SSD"
    case koreaVPS = "KR-VPS"
    case localMTProto = "LOCAL-MT"
    case secretDirect = "SECRET-LOCAL"
}

public struct TurboTelemetrySnapshot {
    public var engineName: String = "AVPlayer-HW"
    public var activeRoute: TurboDataRoute = .l2Disk
    public var ttffMs: Int = 0
    public var lastSeekMs: Int = 0
    public var rebufferCount: Int = 0
    public var bufferedAheadSeconds: Double = 0.0
    public var cachedPercent: Double = 0.0
    public var throughputMBps: Double = 0.0
    public var videoBitrateMbps: Double = 0.0
    public var actualFPS: Double = 0.0
    public var droppedFrames: Int = 0
    public var fastStartStatus: String = "checking"
    public var thermalLabel: String = "Nominal"

    public init() {}
}

public final class TurboTelemetryTracker {
    private let lock = NSLock()
    private var snapshot = TurboTelemetrySnapshot()
    private let openTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var recordedFirstFrame = false
    private var seekStartTime: CFAbsoluteTime?
    private var netSamples: [(t: CFAbsoluteTime, bytes: Int)] = []
    private var cacheSamples: [(t: CFAbsoluteTime, bytes: Int)] = []

    public init(engineName: String, fileSize: Int64, duration: Double) {
        self.snapshot.engineName = engineName
        if duration > 0.1 && fileSize > 0 {
            self.snapshot.videoBitrateMbps = (Double(fileSize) * 8.0 / duration) / 1_000_000.0
        }
    }

    public func markFirstFrameDisplayed() {
        self.lock.lock()
        defer { self.lock.unlock() }
        if !self.recordedFirstFrame {
            self.recordedFirstFrame = true
            self.snapshot.ttffMs = Int((CFAbsoluteTimeGetCurrent() - self.openTime) * 1000.0)
        }
    }

    public func markSeekStarted() {
        self.lock.lock()
        self.seekStartTime = CFAbsoluteTimeGetCurrent()
        self.lock.unlock()
    }

    public func markSeekCompleted() {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let start = self.seekStartTime {
            self.snapshot.lastSeekMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            self.seekStartTime = nil
        }
    }

    public func recordRebuffer() {
        self.lock.lock()
        self.snapshot.rebufferCount += 1
        self.lock.unlock()
    }

    public func recordChunkTransfer(bytes: Int, elapsedSeconds: TimeInterval, route: TurboDataRoute) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.snapshot.activeRoute = route
        guard bytes > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let window: CFAbsoluteTime = 1.5
        let cutoff = now - window

        switch route {
        case .koreaVPS, .localMTProto, .secretDirect:
            self.netSamples.append((now, bytes))
            self.netSamples.removeAll { $0.t < cutoff }
        case .l2Disk:
            self.cacheSamples.append((now, bytes))
            self.cacheSamples.removeAll { $0.t < cutoff }
        case .l1RAM:
            break
        }
        self.recomputeThroughputLocked(now: now, fallbackElapsed: elapsedSeconds)
    }

    private func recomputeThroughputLocked(now: CFAbsoluteTime, fallbackElapsed: TimeInterval) {
        let cutoff = now - 1.8
        self.netSamples.removeAll { $0.t < cutoff }
        self.cacheSamples.removeAll { $0.t < cutoff }

        let activeSamples = !self.netSamples.isEmpty ? self.netSamples : self.cacheSamples
        guard let first = activeSamples.first else {
            self.snapshot.throughputMBps = 0.0
            return
        }
        var totalBytes = 0
        for s in activeSamples {
            totalBytes += s.bytes
        }
        // Aggregate multi-connection throughput across all parallel workers over sliding window
        let span = max(0.35, min(1.8, max(now - first.t, fallbackElapsed)))
        self.snapshot.throughputMBps = (Double(totalBytes) / span) / (1024.0 * 1024.0)
    }

    public func updatePlaybackMetrics(
        bufferedAhead: Double,
        cachedPercent: Double,
        fps: Double,
        droppedFrames: Int,
        fastStartStatus: String? = nil,
        route: TurboDataRoute? = nil
    ) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.recomputeThroughputLocked(now: CFAbsoluteTimeGetCurrent(), fallbackElapsed: 0.5)
        self.snapshot.bufferedAheadSeconds = bufferedAhead
        self.snapshot.cachedPercent = cachedPercent
        self.snapshot.actualFPS = fps
        self.snapshot.droppedFrames = droppedFrames
        if let fs = fastStartStatus {
            self.snapshot.fastStartStatus = fs
        }
        if let r = route {
            self.snapshot.activeRoute = r
        }
        self.snapshot.thermalLabel = Self.thermalString(ProcessInfo.processInfo.thermalState)
    }

    public var currentThroughputBytesPerSec: Double {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.snapshot.throughputMBps * 1024.0 * 1024.0
    }

    public func currentSnapshot() -> TurboTelemetrySnapshot {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.snapshot
    }

    private static func thermalString(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "OK"
        case .fair: return "Warm"
        case .serious: return "Hot"
        case .critical: return "Throttle"
        @unknown default: return "?"
        }
    }
}

/// Compact non-interactive diagnostic HUD displayed in the top-left of fullscreen videos when enabled.
public final class TurboDebugHUDNode: ASDisplayNode {
    private let textNode = ASTextNode()

    public override init() {
        super.init()
        self.isUserInteractionEnabled = false
        self.backgroundColor = UIColor(white: 0.0, alpha: 0.58)
        self.cornerRadius = 8.0
        self.clipsToBounds = true
        self.textNode.maximumNumberOfLines = 4
        self.addSubnode(self.textNode)
    }

    public func update(snapshot: TurboTelemetrySnapshot, containerSize: CGSize) {
        let line1 = String(
            format: "TURBO [%@] %@ | TTFF %dms | Seek %dms",
            snapshot.engineName,
            snapshot.activeRoute.rawValue,
            snapshot.ttffMs,
            snapshot.lastSeekMs
        )
        let line2 = String(
            format: "Buf %.1fs | Cache %.0f%% | %.2f MB/s (vid %.1fM)",
            snapshot.bufferedAheadSeconds,
            snapshot.cachedPercent,
            snapshot.throughputMBps,
            snapshot.videoBitrateMbps
        )
        let line3 = String(
            format: "Rebuf %d | FPS %.0f (drop %d) | %@ | T:%@",
            snapshot.rebufferCount,
            snapshot.actualFPS,
            snapshot.droppedFrames,
            snapshot.fastStartStatus,
            snapshot.thermalLabel
        )
        let text = "\(line1)\n\(line2)\n\(line3)"
        let font = UIFont.monospacedSystemFont(ofSize: 10.0, weight: .medium)
        self.textNode.attributedText = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor(red: 0.72, green: 0.98, blue: 0.78, alpha: 1.0),
            ]
        )
        let logicalW = min(340.0, max(220.0, containerSize.width - 24.0))
        let measured = self.textNode.measure(CGSize(width: logicalW - 14.0, height: 80.0))
        let boxSize = CGSize(width: measured.width + 14.0, height: measured.height + 10.0)
        // GalleryVideoDecoration layouts contentNode at 2x pixel dimensions (e.g. 3840x2160pt) and zooms down.
        // Keep HUD's own backing bounds small (<350pt) and match Gallery's coordinate scale via layer transform.
        let visualScale = max(1.0, containerSize.width / 390.0)
        self.bounds = CGRect(origin: .zero, size: boxSize)
        self.textNode.frame = CGRect(x: 7.0, y: 5.0, width: measured.width, height: measured.height)
        self.transform = CATransform3DMakeScale(visualScale, visualScale, 1.0)
        self.position = CGPoint(
            x: (12.0 + boxSize.width * 0.5) * visualScale,
            y: (54.0 + boxSize.height * 0.5) * visualScale
        )
    }
}
