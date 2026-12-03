import Foundation

/// Control-owned analysis cache. Keep the original product order (including
/// candidate-frequency refinement) so preamp decisions retain every bit.
final class HeadroomAnalysisCache {
    struct Result {
        let recommended: Double
        let magnitudeDB: [Float]
    }
    private struct Band {
        let coefficient: BiquadCoefficients
        let magnitudes: [Double]
    }
    private var sampleRate: Double = 0
    private var frequencies: [Double] = []
    private var bands: [Band] = []

    func analyse(coefficients: [SVFCoefficients], bypassFlags: [Bool], activeBandCount: Int,
                 sampleRate: Double, candidateFrequencies: [Double] = []) -> Result {
        let gridPoints = 512
        guard sampleRate > 0, activeBandCount > 0 else {
            return Result(recommended: 0, magnitudeDB: .init(repeating: 0, count: gridPoints))
        }
        if self.sampleRate != sampleRate {
            self.sampleRate = sampleRate
            let logRatio = log(sampleRate * 0.498 / 10.0)
            frequencies = (0..<gridPoints).map { 10.0 * exp(Double($0) / Double(gridPoints - 1) * logRatio) }
            bands.removeAll(keepingCapacity: true)
        }
        let limit = min(activeBandCount, min(coefficients.count, bypassFlags.count))
        let converted = coefficients.prefix(limit).map { $0.toBiquadCoefficients() }
        var active: [BiquadCoefficients] = []
        var product = [Double](repeating: 1, count: gridPoints)
        for index in 0..<limit {
            let coefficient = converted[index]
            if index >= bands.count || bands[index].coefficient != coefficient {
                let values = frequencies.map { SVFMath.digitalMagnitudeSquared(coefficient, sampleRate: sampleRate, at: $0) }
                let band = Band(coefficient: coefficient, magnitudes: values)
                if index < bands.count { bands[index] = band } else { bands.append(band) }
            }
            guard !bypassFlags[index], coefficient != .identity else { continue }
            active.append(coefficient)
            for k in 0..<gridPoints { product[k] *= bands[index].magnitudes[k] }
        }
        guard !active.isEmpty else {
            return Result(recommended: 0, magnitudeDB: .init(repeating: 0, count: gridPoints))
        }
        var maxMagSq = 0.0
        for value in product where value > maxMagSq { maxMagSq = value }
        for frequency in candidateFrequencies where frequency >= 10 && frequency <= sampleRate * 0.498 {
            let value = HeadroomAnalyzer.compositeMagnitudeSquared(active, sampleRate: sampleRate, at: frequency)
            if value > maxMagSq { maxMagSq = value }
        }
        let maxGainDB = 10.0 * log10(max(1e-30, maxMagSq))
        let vector = product.map { Float(10.0 * log10(max(1e-30, $0))) }
        return Result(recommended: maxGainDB <= 0.001 ? 0 : -(maxGainDB + 0.2), magnitudeDB: vector)
    }
}
