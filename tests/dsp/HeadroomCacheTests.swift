import XCTest
@testable import equmaczer

final class HeadroomCacheTests: XCTestCase {
    func testCacheRetainsEveryBitThroughEditsBypassCountsAndRateChanges() {
        let cache = HeadroomAnalysisCache()
        for rate in [8000.0, 44100, 48000, 96000, 768000] {
            var coefficients: [SVFCoefficients] = (0..<64).map { index in
                let frequency = min(rate * 0.45, 20.0 * pow(900.0, Double(index) / 63.0))
                let q: Double = index % 2 == 0 ? 15 : 0.5
                let gain: Double = index % 3 == 0 ? 12 : -6
                return SVFMath.calculateDecrampedSVF(type: .parametric, sampleRate: rate,
                    frequency: frequency, q: q, gain: gain)
            }
            for edit in 0..<8 {
                coefficients[edit] = SVFMath.calculateDecrampedSVF(type: .lowShelf, sampleRate: rate,
                    frequency: 100, q: 0.707, gain: Double(edit) - 4)
                let flags = (0..<64).map { ($0 + edit) % 5 == 0 }
                let count = edit == 3 ? 10 : 64
                let candidates = [20.0, 100, 1000, min(20000, rate * 0.49)]
                let result = cache.analyse(coefficients: coefficients, bypassFlags: flags,
                    activeBandCount: count, sampleRate: rate, candidateFrequencies: candidates)
                let expected = HeadroomAnalyzer.recommendedAutoPreampDB(svfCoefficients: coefficients,
                    bypassFlags: flags, activeBandCount: count, sampleRate: rate, candidateFrequencies: candidates)
                let vector = HeadroomAnalyzer.compositeMagnitudeDBVector(svfCoefficients: coefficients,
                    bypassFlags: flags, activeBandCount: count, sampleRate: rate)
                XCTAssertEqual(result.recommended.bitPattern, expected.bitPattern)
                XCTAssertEqual(result.magnitudeDB.map(\.bitPattern), vector.map(\.bitPattern))
            }
        }
    }
}
