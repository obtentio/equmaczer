// equmaczer — Copyright (C) 2026 obtentio. Licensed under the GNU GPL v3 (see LICENSE).
import Accelerate
import Atomics
import Foundation

/// Real-time output spectrum: the audio thread feeds the final output
/// samples into a single-producer ring; the control side runs a
/// Hann-windowed vDSP FFT and folds it into log-spaced bands with
/// per-band smoothing (fast attack, slow release).
///
/// A live spectrum of the signal being shaped is the one visual an EQ
/// was missing here — the stage shows the composite curve's effect on
/// real programme, not on silence. Implemented natively on the meter
/// pipeline; no third-party code.
final class SpectrumAnalyzer {
    static let bandCount = 48
    static let fftSize = 2048
    static let floorDB: Float = -90
    private static let log2Size = vDSP_Length(11)  // log2(fftSize)

    private static let ringCapacity = 8192

    private let ring: UnsafeMutablePointer<Float>
    private let writeCounter = ManagedAtomic<Int>(0)
    private let readCounter = ManagedAtomic<Int>(0)
    private let droppedSamples = ManagedAtomic<Int>(0)
    // Control-owned snapshot survives FFT/smoothing ticks with no new publication.
    private var latestSamples = [Float](repeating: 0, count: fftSize)
    var droppedSampleCount: Int { droppedSamples.load(ordering: .relaxed) }
    private var sampleRate: Double = 48000
    private var samples = [Float](repeating: 0, count: fftSize)
    private var realPart = [Float](repeating: 0, count: fftSize / 2)
    private var imagPart = [Float](repeating: 0, count: fftSize / 2)
    private var magnitudes = [Float](repeating: 0, count: fftSize / 2)
    private var bandBins: [ClosedRange<Int>?] = []

    private var smoothed: [Float]
    private let window: [Float]
    /// Sum of the window values — the FFT's coherent gain. Levels are
    /// normalised by it (and by the zrip transform's factor of two),
    /// so a bin-centred full-scale sine reads 0 dB.
    private let windowSum: Float
    private var fftSetup: FFTSetup?

    init() {
        ring = .allocate(capacity: Self.ringCapacity)
        ring.initialize(repeating: 0, count: Self.ringCapacity)
        smoothed = [Float](repeating: Self.floorDB, count: Self.bandCount)
        var hann = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&hann, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        window = hann
        windowSum = hann.reduce(0, +)
        fftSetup = vDSP_create_fftsetup(Self.log2Size, FFTRadix(kFFTRadix2))
        configure(sampleRate: sampleRate)
    }

    deinit {
        ring.deinitialize(count: Self.ringCapacity)
        ring.deallocate()
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    func configure(sampleRate: Double) {
        if sampleRate.isFinite && sampleRate > 0 {
            self.sampleRate = sampleRate
            bandBins = (0..<Self.bandCount).map { band in
                let low = 20.0 * pow(1000.0, Double(band) / Double(Self.bandCount))
                let high = 20.0 * pow(1000.0, Double(band + 1) / Double(Self.bandCount))
                return Self.bins(low: low, high: high, sampleRate: sampleRate)
            }
        }
    }

    /// Control side only. Release queued data and reseed a newly visible display;
    /// producer-owned indices/payload are never reset or overwritten here.
    func resetDisplay() {
        readCounter.store(writeCounter.load(ordering: .acquiring), ordering: .releasing)
        for i in latestSamples.indices { latestSamples[i] = 0 }
        for i in smoothed.indices { smoothed[i] = Self.floorDB }
    }

    /// Pure bin geometry, shared by the FFT fold and exhaustive rate validation.
    static func bins(low: Double, high: Double, sampleRate: Double) -> ClosedRange<Int>? {
        guard sampleRate.isFinite, sampleRate > 0, low < sampleRate * 0.5 else { return nil }
        let half = fftSize / 2
        let binWidth = sampleRate / Double(fftSize)
        let first = min(half - 1, max(1, Int(low / binWidth)))
        let last = min(half - 1, max(first, Int(high / binWidth) - 1))
        return first...last
    }

    /// Audio thread: appends the mono mix of the first two channels.
    func feed(buffers: [UnsafePointer<Float>], frameCount: Int) {
        guard !buffers.isEmpty, frameCount > 0 else { return }
        var counter = writeCounter.load(ordering: .relaxed)
        let read = readCounter.load(ordering: .acquiring)
        let accepted = min(frameCount, Self.ringCapacity - (counter - read))
        if accepted < frameCount {
            droppedSamples.wrappingIncrement(by: frameCount - accepted, ordering: .relaxed)
        }
        let hasSecond = buffers.count > 1
        for i in 0..<accepted {
            var sample = buffers[0][i]
            if hasSecond {
                sample = (sample + buffers[1][i]) * 0.5
            }
            ring[counter & (Self.ringCapacity - 1)] = sample
            counter += 1
        }
        writeCounter.store(counter, ordering: .releasing)
    }

    /// Control side: the latest band levels in dBFS, smoothed. Band
    /// centres are log-spaced from 20 Hz to 20 kHz; each band reports
    /// the strongest FFT bin inside it.
    func computeBands() -> [Float] {
        let size = Self.fftSize
        let total = writeCounter.load(ordering: .acquiring)
        guard total > 0, let fftSetup else { return smoothed }

        // Latest `size` samples, oldest first. The producer cannot reuse these
        // slots until the reader releases them after copying its owned snapshot.
        let read = readCounter.load(ordering: .relaxed)
        if total > read {
            let available = min(total - read, size)
            let start = total - available
            // Keep the preceding window tail when a display tick has < FFT-size
            // new samples (e.g. 1600 frames at 48 kHz / 30 Hz).
            for i in 0..<(size - available) { latestSamples[i] = latestSamples[i + available] }
            for i in 0..<available {
                latestSamples[size - available + i] = ring[(start + i) & (Self.ringCapacity - 1)]
            }
            readCounter.store(total, ordering: .releasing)
        }
        vDSP_vmul(latestSamples, 1, window, 1, &samples, 1, vDSP_Length(size))

        // Real FFT via split-complex packing.
        let half = size / 2
        samples.withUnsafeBufferPointer { ptr in
            realPart.withUnsafeMutableBufferPointer { realPtr in
                imagPart.withUnsafeMutableBufferPointer { imagPtr in
                    var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                    ptr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, Self.log2Size, FFTDirection(FFT_FORWARD))
                }
            }
        }

        // Magnitudes, scaled so a full-scale sine reads ~0 dB.
        realPart.withUnsafeBufferPointer { realPtr in
            imagPart.withUnsafeBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: UnsafeMutablePointer(mutating: realPtr.baseAddress!),
                                            imagp: UnsafeMutablePointer(mutating: imagPtr.baseAddress!))
                magnitudes.withUnsafeMutableBufferPointer { magPtr in
                    vDSP_zvmags(&split, 1, magPtr.baseAddress!, 1, vDSP_Length(half))
                }
            }
        }
        let scale = 1.0 / windowSum

        for band in 0..<Self.bandCount {
            // Bands wholly above Nyquist have no bins; never construct an inverted range.
            guard let bins = bandBins[band] else {
                smoothed[band] = Self.floorDB
                continue
            }

            var peakSquared: Float = 0
            for bin in bins {
                if magnitudes[bin] > peakSquared { peakSquared = magnitudes[bin] }
            }
            let peak = sqrt(peakSquared) * scale
            let db = peak > 1e-6 ? 20 * log10(peak) : Self.floorDB
            let target = max(Self.floorDB, db)

            let current = smoothed[band]
            let factor: Float = target > current ? 0.55 : 0.12
            smoothed[band] = current + (target - current) * factor
        }
        return smoothed
    }
}
