// equmaczer — Copyright (C) 2026 obtentio. Licensed under the GNU GPL v3 (see LICENSE).
import Foundation

/// Control-thread loudness maths over block energies drained from
/// `LoudnessProbe`s: BS.1770-4 gated integrated loudness, short-term
/// and momentary loudness, and the pre/post-EQ loudness delta that
/// drives loudness-matched bypass.
///
/// Gating follows BS.1770-4: an absolute gate at −70 LUFS, then a
/// relative gate 10 LU below the ungated measurement, recomputed
/// once. The bypass delta uses paired blocks gated on programme
/// presence only (a ratio over the same material needs no relative
/// gate) and requires at least 3 seconds of gated programme before
/// it is considered real.
final class LoudnessMeter {
    private(set) var integratedLUFS: Double?
    private(set) var shortTermLUFS: Double?
    private(set) var momentaryLUFS: Double?
    /// Loudness the EQ path adds (post − pre, dB). Nil until enough
    /// gated programme has been measured.
    private(set) var bypassDeltaDB: Double?

    private var displayBlocks = LoudnessHistory(capacity: maxBlocks)
    private var preBlocks = LoudnessHistory(capacity: maxBlocks)
    private var postBlocks = LoudnessHistory(capacity: maxBlocks)

    /// One hour of blocks at the 100 ms hop; older blocks drop off.
    private static let maxBlocks = 36_000
    private static let absoluteGateLUFS = -70.0
    private static let deltaGateLUFS = -60.0
    private static let deltaMinimumPairs = 30

    func reset() {
        displayBlocks.removeAll()
        preBlocks.removeAll()
        postBlocks.removeAll()
        integratedLUFS = nil
        shortTermLUFS = nil
        momentaryLUFS = nil
        bypassDeltaDB = nil
    }

    /// A restage changed the EQ the paired delta describes. The
    /// paired histories are cleared — left in place, the delta
    /// becomes a decaying blend of the old and new configurations
    /// (the histories hold up to an hour of blocks). The held delta
    /// is not zeroed: it is shifted by the restage's total preamp
    /// change, which moves post-EQ loudness broadband, so the match
    /// stays within ~1 LU until fresh gated pairs refine it. With
    /// no converged delta to shift, the seed is the new total
    /// preamp itself. Display history is programme history and is
    /// kept — it measures what actually played.
    func restage(preampDeltaDB: Double, absoluteSeedDB: Double) {
        preBlocks.removeAll()
        postBlocks.removeAll()
        if let previous = bypassDeltaDB {
            bypassDeltaDB = min(12.0, max(-12.0, previous + preampDeltaDB))
        } else if absoluteSeedDB != 0 {
            bypassDeltaDB = min(12.0, max(-12.0, absoluteSeedDB))
        }
    }

    /// Appends freshly drained blocks and recomputes all readings.
    /// Pre and post blocks arrive paired (fed identical frame
    /// sequences while the EQ runs), so histories stay index-aligned.
    func ingest(display: [Double], pre: [Double], post: [Double]) {
        if !display.isEmpty {
            displayBlocks.append(contentsOf: display)
            momentaryLUFS = Self.loudness(ofZ: displayBlocks.last ?? 0)
            shortTermLUFS = Self.loudness(ofZ: displayBlocks.suffix(30).reduce(0, +) / Double(min(30, displayBlocks.count)))
            integratedLUFS = Self.gatedIntegratedLUFS(blockZ: displayBlocks)
        }
        if !pre.isEmpty || !post.isEmpty {
            preBlocks.append(contentsOf: pre)
            postBlocks.append(contentsOf: post)
            bypassDeltaDB = Self.pairedDeltaDB(pre: preBlocks, post: postBlocks) ?? bypassDeltaDB
        }
    }

    // MARK: - Pure maths (tested directly)

    /// LUFS for a summed channel mean square (z), per BS.1770.
    static func loudness(ofZ z: Double) -> Double? {
        guard z > 0 else { return nil }
        return -0.691 + 10.0 * log10(z)
    }

    /// Two-pass gated integrated loudness over block energies.
    static func gatedIntegratedLUFS<Blocks: Collection>(blockZ: Blocks) -> Double? where Blocks.Element == Double {
        var absoluteSum = 0.0
        var absoluteCount = 0
        for value in blockZ where (loudness(ofZ: value) ?? -.infinity) > absoluteGateLUFS {
            absoluteSum += value
            absoluteCount += 1
        }
        guard absoluteCount > 0 else { return nil }
        guard let ungated = loudness(ofZ: absoluteSum / Double(absoluteCount)) else { return nil }
        let relativeThreshold = ungated - 10.0
        var sum = 0.0
        var count = 0
        for value in blockZ {
            let level = loudness(ofZ: value) ?? -.infinity
            if level > absoluteGateLUFS && level > relativeThreshold {
                sum += value
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return loudness(ofZ: sum / Double(count))
    }

    /// Loudness difference between paired pre/post block energies.
    static func pairedDeltaDB<Pre: RandomAccessCollection, Post: RandomAccessCollection>(pre: Pre, post: Post) -> Double?
        where Pre.Element == Double, Post.Element == Double, Pre.Index == Int, Post.Index == Int {
        let pairCount = min(pre.count, post.count)
        var sumPre = 0.0
        var sumPost = 0.0
        var gatedPairs = 0
        for index in 0..<pairCount {
            let loudest = max(loudness(ofZ: pre[index]) ?? -.infinity, loudness(ofZ: post[index]) ?? -.infinity)
            guard loudest > deltaGateLUFS else { continue }
            sumPre += pre[index]
            sumPost += post[index]
            gatedPairs += 1
        }
        guard gatedPairs >= deltaMinimumPairs, sumPre > 0, sumPost > 0 else { return nil }
        return 10.0 * log10(sumPost / sumPre)
    }
}
