import Atomics
import XCTest
@testable import equmaczer

private final class LimiterOwner: @unchecked Sendable {
    let limiter = TruePeakLimiter(ceilingDBTP: -2)
    let finished = ManagedAtomic<Bool>(false)
}

final class LimiterTelemetryOptimisationTests: XCTestCase {
    func testBlockTelemetryAndSamplesMatchOriginalForIndependentAndLinkedModes() {
        for linked in [false, true] {
            let old = LegacyTruePeakLimiter(ceilingDBTP: -2), oldRight = LegacyTruePeakLimiter(ceilingDBTP: -2)
            let new = TruePeakLimiter(ceilingDBTP: -2), newRight = TruePeakLimiter(ceilingDBTP: -2)
            for block in 0..<40 {
                let count = [1, 64, 256, 4097][block % 4]
                var l = (0..<count).map { Float(sin(Double($0 + block * 256) * 0.71)) * (block % 5 == 0 ? 2 : 0.1) }
                var r = l.map { $0 * -0.75 }, expectedL = l, expectedR = r
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        if linked { new.processLinkedPairInPlace(other: newRight, leftBuffer: lp.baseAddress!, rightBuffer: rp.baseAddress!, frameCount: count) }
                        else { new.processInPlace(buffer: lp.baseAddress!, frameCount: count); newRight.processInPlace(buffer: rp.baseAddress!, frameCount: count) }
                    }
                }
                expectedL.withUnsafeMutableBufferPointer { lp in
                    expectedR.withUnsafeMutableBufferPointer { rp in
                        if linked { old.processLinkedPairInPlace(other: oldRight, leftBuffer: lp.baseAddress!, rightBuffer: rp.baseAddress!, frameCount: count) }
                        else { old.processInPlace(buffer: lp.baseAddress!, frameCount: count); oldRight.processInPlace(buffer: rp.baseAddress!, frameCount: count) }
                    }
                }
                XCTAssertEqual(l.map(\.bitPattern), expectedL.map(\.bitPattern))
                XCTAssertEqual(r.map(\.bitPattern), expectedR.map(\.bitPattern))
                if block % 3 == 0 {
                    XCTAssertEqual(new.consumeMaxGainReductionDB().bitPattern, old.consumeMaxGainReductionDB().bitPattern)
                    XCTAssertEqual(newRight.consumeMaxGainReductionDB().bitPattern, oldRight.consumeMaxGainReductionDB().bitPattern)
                }
            }
            XCTAssertEqual(new.consumeMaxGainReductionDB().bitPattern, old.consumeMaxGainReductionDB().bitPattern)
        }
    }

    func testConcurrentReaderNeverLosesASingleSamplePeakAcrossBlockPublication() {
        let owner = LimiterOwner()
        let reference = LegacyTruePeakLimiter(ceilingDBTP: -2)
        var signal = [Float](repeating: 0, count: 16384)
        signal[50] = 4
        signal.withUnsafeMutableBufferPointer { reference.processInPlace(buffer: $0.baseAddress!, frameCount: $0.count) }
        let expected = reference.consumeMaxGainReductionDB()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue(label: "limiter.writer").async {
            var input = [Float](repeating: 0, count: 16384)
            input[50] = 4
            input.withUnsafeMutableBufferPointer { owner.limiter.processInPlace(buffer: $0.baseAddress!, frameCount: $0.count) }
            owner.finished.store(true, ordering: .releasing)
            group.leave()
        }
        var maximum: Float = 0
        while !owner.finished.load(ordering: .acquiring) {
            maximum = max(maximum, owner.limiter.consumeMaxGainReductionDB())
        }
        maximum = max(maximum, owner.limiter.consumeMaxGainReductionDB())
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(maximum.bitPattern, expected.bitPattern)
        XCTAssertEqual(owner.limiter.consumeMaxGainReductionDB(), 0)
    }
}
