import Atomics
import Foundation

/// Cheap, always-on programme energy for hearing dose. The output callback owns
/// cumulative totals; the control side consumes interval differences. A bounded
/// triple buffer publishes coherent snapshots without waiting, allocating or
/// losing exposure when intermediate publications coalesce. Visual meters sleep.
final class OutputEnergyProbe {
    private struct Snapshot {
        var left = 0.0
        var right = 0.0
        var frames: UInt64 = 0
    }
    private let snapshots: UnsafeMutablePointer<Snapshot>
    private let middle = ManagedAtomic<Int>(1)
    private var back = 2                    // output callback only
    private var total = Snapshot()          // output callback only
    private var front = 0                   // control side only
    private var previous = Snapshot()       // control side only

    init() {
        snapshots = .allocate(capacity: 3)
        snapshots.initialize(repeating: Snapshot(), count: 3)
    }

    deinit {
        snapshots.deinitialize(count: 3)
        snapshots.deallocate()
    }

    @inline(__always)
    func feed(left: UnsafePointer<Float>, right: UnsafePointer<Float>?, frameCount: Int) {
        guard frameCount > 0 else { return }
        let other = right ?? left
        var leftEnergy = 0.0, rightEnergy = 0.0
        for i in 0..<frameCount {
            let l = left[i].isFinite ? Double(left[i]) : 0
            let r = other[i].isFinite ? Double(other[i]) : 0
            leftEnergy += l * l
            rightEnergy += r * r
        }
        total.left += leftEnergy
        total.right += rightEnergy
        total.frames &+= UInt64(frameCount)
        snapshots[back] = total
        back = middle.exchange(back | 4, ordering: .acquiringAndReleasing) & 3
    }

    /// RMS of the louder channel over *all* frames since the last read. Nil means
    /// no fresh frames, so stopped callbacks cannot repeat a stale exposure level.
    func consumeRMSDB() -> Float? {
        guard middle.load(ordering: .acquiring) & 4 != 0 else { return nil }
        front = middle.exchange(front, ordering: .acquiringAndReleasing) & 3
        let latest = snapshots[front]
        let frames = latest.frames &- previous.frames
        let energy = max(latest.left - previous.left, latest.right - previous.right, 0)
        previous = latest
        guard frames > 0 else { return nil }
        let meanSquare = energy / Double(frames)
        return meanSquare > 1e-9 ? Float(10 * log10(meanSquare)) : -90
    }
}
