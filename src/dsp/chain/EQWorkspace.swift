import Foundation

/// Borrowed sequentially by chains on one render callback. Each chain keeps its
/// Float boundary and original chunk size; no recursive filter state is shared.
final class EQWorkspace {
    let capacity: Int
    let samples: UnsafeMutablePointer<Double>

    init(maxFrameCount: UInt32) {
        capacity = min(max(Int(maxFrameCount), 256), 4096)
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
    }

    deinit {
        samples.deinitialize(count: capacity)
        samples.deallocate()
    }
}
