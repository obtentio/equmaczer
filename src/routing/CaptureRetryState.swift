// equmaczer — Copyright (C) 2026 obtentio. Licensed under the GNU GPL v3 (see LICENSE).

/// Session-local liveness recovery: one tap rebuild, then bounded fallback.
struct CaptureRetryState {
    private(set) var failedCaptureModes: Set<CaptureMode> = []
    private(set) var notice: String?
    private var processTapRetried = false

    mutating func handleDeadRoute(
        _ mode: CaptureMode,
        preference: CaptureMode,
        isManualMode: Bool,
        supportsSharedMemory: Bool
    ) -> CaptureMode? {
        if mode == .processTap && !processTapRetried {
            processTapRetried = true
            return .processTap
        }

        failedCaptureModes.insert(mode)
        let next = CaptureRoutePlanner.nextCandidate(
            after: failedCaptureModes,
            preference: preference,
            isManualMode: isManualMode,
            supportsSharedMemory: supportsSharedMemory
        )
        if let next {
            if mode == .processTap {
                notice = "Process Tap heard no audio — if music was playing, check the audio-capture permission (System Settings → Privacy & Security → Screen & System Audio Recording). Switched to \(next.displayName)."
            } else {
                notice = "\(mode.displayName) produced no audio — switched to \(next.displayName)."
            }
        } else {
            notice = "No capture route produced audio — routing stopped."
        }
        return next
    }

    /// A capture route failed to configure or start (for example a sample-rate
    /// mismatch on the driver route). Excludes the failed mode and falls back
    /// to the next candidate, including Process Tap when a driver route cannot
    /// match the output rate in automatic mode.
    mutating func handleStartFailure(
        _ mode: CaptureMode,
        preference: CaptureMode,
        isManualMode: Bool,
        supportsSharedMemory: Bool,
        isSampleRateMismatch: Bool = false
    ) -> CaptureMode? {
        failedCaptureModes.insert(mode)
        var next = CaptureRoutePlanner.nextCandidate(
            after: failedCaptureModes,
            preference: preference,
            isManualMode: isManualMode,
            supportsSharedMemory: supportsSharedMemory
        )
        // If the driver itself cannot match the output rate, HAL input on the
        // same driver would hit the same rate wall; prefer Process Tap directly.
        if isSampleRateMismatch, !isManualMode, mode != .processTap,
           !failedCaptureModes.contains(.processTap) {
            next = .processTap
        } else if next == nil, !isManualMode, !failedCaptureModes.contains(.processTap) {
            next = .processTap
        }
        if let next {
            notice = "\(mode.displayName) could not start — switched to \(next.displayName)."
        } else {
            notice = "No capture route could start — routing stopped."
        }
        return next
    }
}
