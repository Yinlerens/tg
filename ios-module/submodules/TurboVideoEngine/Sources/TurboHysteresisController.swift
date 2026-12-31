import Foundation

/// Hysteresis buffer & seek debounce state machine.
/// Prevents stock Telegram's stutter cycle (buffering 0.2s -> play -> stall -> buffer 0.2s).
public final class TurboHysteresisController {
    public enum BufferDecision: Equatable {
        case keepPlaying
        case holdForBuffer(progress: Double)
        case resumeNow
    }

    private let initialStartSeconds: Double = 0.8
    private let minResumeSeconds: Double = 2.5
    private let maxResumeSeconds: Double = 4.5

    private var isInRebufferState: Bool = true
    private var isInitialStartup: Bool = true
    private var seekDebounceWorkItem: DispatchWorkItem?
    private let debounceQueue = DispatchQueue.main

    public init() {}

    public func evaluate(
        bufferedAheadSeconds: Double,
        remainingDurationSeconds: Double,
        cachedPercent: Double,
        measuredThroughputBps: Double,
        estimatedBitrateBps: Double
    ) -> BufferDecision {
        // Near end of video or virtually fully cached: never block playback
        if remainingDurationSeconds <= 1.2 || cachedPercent >= 96.0 {
            self.isInRebufferState = false
            self.isInitialStartup = false
            return .resumeNow
        }

        if self.isInitialStartup {
            if bufferedAheadSeconds >= self.initialStartSeconds {
                self.isInitialStartup = false
                self.isInRebufferState = false
                return .resumeNow
            }
            let p = max(0.0, min(0.99, bufferedAheadSeconds / self.initialStartSeconds))
            return .holdForBuffer(progress: p)
        }

        let targetResume = self.dynamicResumeThreshold(
            throughputBps: measuredThroughputBps,
            bitrateBps: estimatedBitrateBps
        )

        if self.isInRebufferState {
            if bufferedAheadSeconds >= targetResume {
                self.isInRebufferState = false
                return .resumeNow
            }
            let p = max(0.0, min(0.99, bufferedAheadSeconds / targetResume))
            return .holdForBuffer(progress: p)
        } else {
            if bufferedAheadSeconds < 0.25 {
                self.isInRebufferState = true
                return .holdForBuffer(progress: 0.0)
            }
            return .keepPlaying
        }
    }

    public func noteSeekInitiated() {
        self.isInRebufferState = true
        self.isInitialStartup = true
    }

    public func debounceSeek(delay: TimeInterval = 0.16, action: @escaping () -> Void) {
        self.seekDebounceWorkItem?.cancel()
        let item = DispatchWorkItem(block: action)
        self.seekDebounceWorkItem = item
        self.debounceQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    public func cancelPendingSeek() {
        self.seekDebounceWorkItem?.cancel()
        self.seekDebounceWorkItem = nil
    }

    private func dynamicResumeThreshold(throughputBps: Double, bitrateBps: Double) -> Double {
        guard throughputBps > 0.0, bitrateBps > 0.0 else {
            return self.minResumeSeconds
        }
        let ratio = throughputBps / bitrateBps
        if ratio >= 2.0 {
            return self.minResumeSeconds
        } else if ratio >= 1.1 {
            return 3.2
        } else {
            // Network currently slower than video bitrate -> build deeper cushion before resuming
            return self.maxResumeSeconds
        }
    }
}
