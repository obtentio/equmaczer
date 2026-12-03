import XCTest
@testable import equmaczer

final class RestageContinuityTests: XCTestCase {
    private func residual(changeGain: Bool) -> Float {
        let restaged = EQChain(maxFrameCount: 256)
        let continuous = EQChain(maxFrameCount: 256)
        let initial = SVFMath.calculateDecrampedSVF(type: .lowShelf, sampleRate: 48000, frequency: 200, q: 0.707, gain: 12)
        for chain in [restaged, continuous] {
            chain.stageFullUpdate(coefficients: [initial], bypassFlags: [false], activeBandCount: 1, layerBypass: false)
            chain.applyPendingUpdates()
        }
        var peak: Float = 0
        for block in 0..<100 {
            if block == 40 {
                let next = changeGain ? SVFMath.calculateDecrampedSVF(type: .lowShelf, sampleRate: 48000, frequency: 200, q: 0.707, gain: 8) : initial
                restaged.stageFullUpdate(coefficients: [next], bypassFlags: [false], activeBandCount: 1, layerBypass: false)
                if changeGain { continuous.stageBandUpdate(index: 0, coefficients: next, bypass: false) }
            }
            var a = (0..<256).map { Float(0.1 * sin(2 * Double.pi * 50 * Double(block * 256 + $0) / 48000)) }
            var b = a
            restaged.applyPendingUpdates()
            continuous.applyPendingUpdates()
            a.withUnsafeMutableBufferPointer { restaged.process(buffer: $0.baseAddress!, frameCount: 256) }
            b.withUnsafeMutableBufferPointer { continuous.process(buffer: $0.baseAddress!, frameCount: 256) }
            for i in a.indices { peak = max(peak, abs(a[i] - b[i])) }
        }
        return peak
    }

    func testUnchangedFullRestageNullsExactly() {
        let peak = residual(changeGain: false)
        print("B3 unchanged restage peak residual: \(peak)")
        XCTAssertEqual(peak, 0)
    }

    func testCorrectionRecomposeSmoothsLikeIncrementalUpdate() {
        let peak = residual(changeGain: true)
        print("B3 correction recompose peak residual: \(peak)")
        XCTAssertEqual(peak, 0)
    }
}
