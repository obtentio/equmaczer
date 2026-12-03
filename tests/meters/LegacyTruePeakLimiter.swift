import Atomics
import Foundation
@testable import equmaczer

final class LegacyTruePeakLimiter {
    private let detector = TruePeakDetector()
    private let lookaheadLength = 12
    /// Samples between detector recognition and the delayed peak's exit:
    /// the 12-sample lookahead minus the detector's 5.5-sample group delay.
    private let attackSteps = 6
    private let delayLine: UnsafeMutablePointer<Float>
    private var writePos: Int = 0
    private var currentGain: Float = 1.0
    private var targetGain: Float = 1.0
    private var attackStep: Float = 0.0
    private var attackCounter: Int = 0
    private var holdCounter: Int = 0
    /// Post-peak hold in samples: the attack window plus 25 ms at the configured rate.
    private var holdSamples: Int = 1206
    /// Release pole for an 80 ms time constant at the configured sample rate.
    private var releaseCoeff: Float = 0.99974

    /// Shallowest gain applied since the control side last consumed
    /// the peak gain reduction (linear Float bit pattern; 1.0 = no limiting).
    /// Atomic for race-free audio-thread writes and control-thread consume.
    private let minGainSinceReadAtomic = ManagedAtomic<UInt32>(Float(1.0).bitPattern)

    /// Control side: the peak gain reduction in dB (>= 0) since the
    /// last call; atomically resets the tracker to unity.
    func consumeMaxGainReductionDB() -> Float {
        let bits = minGainSinceReadAtomic.exchange(Float(1.0).bitPattern, ordering: .acquiringAndReleasing)
        let minGain = Float(bitPattern: bits)
        guard minGain < 1.0 else { return 0 }
        return -20.0 * log10f(minGain)
    }

    /// Linear ceiling amplitude.
    let ceilingLinear: Float

    init(ceilingDBTP: Float = -0.15) {
        self.ceilingLinear = pow(10.0, ceilingDBTP / 20.0)
        delayLine = UnsafeMutablePointer<Float>.allocate(capacity: lookaheadLength)
        delayLine.initialize(repeating: 0.0, count: lookaheadLength)
    }

    deinit {
        delayLine.deinitialize(count: lookaheadLength)
        delayLine.deallocate()
    }

    /// Derives hold and release from the sample rate. Call from the control side
    /// when the pipeline is configured; the defaults assume 48 kHz.
    func configure(sampleRate: Double) {
        holdSamples = attackSteps + Int(0.025 * sampleRate + 0.5)
        releaseCoeff = Float(exp(-1.0 / (0.080 * sampleRate)))
    }

    @inline(__always)
    func reset() {
        detector.reset()
        for i in 0..<lookaheadLength {
            delayLine[i] = 0.0
        }
        writePos = 0
        currentGain = 1.0
        targetGain = 1.0
        attackStep = 0.0
        attackCounter = 0
        holdCounter = 0
        minGainSinceReadAtomic.store(Float(1.0).bitPattern, ordering: .relaxed)
    }

    /// Advances the gain state machine by one sample and returns the
    /// gain to apply. This is the single definition of the attack /
    /// hold / release behaviour, shared by independent and linked
    /// processing so the two can never drift apart.
    @inline(__always)
    private func stepGain(requiredGain: Float) -> Float {
        if requiredGain < targetGain {
            // Ramp down across the remaining lookahead. A mid-ramp peak that
            // demands a steeper descent steepens the slope; a shallower one
            // never flattens it, so a peak already in flight stays covered.
            let candidateStep = (requiredGain - currentGain) / Float(attackSteps)
            if attackCounter == 0 || candidateStep < attackStep {
                attackStep = candidateStep
            }
            targetGain = requiredGain
            attackCounter = attackSteps
        }
        if requiredGain < 1.0 {
            // The programme is still at the ceiling, whether or not it
            // demands a deeper cut than the standing one: keep holding.
            // Refreshing only on deeper cuts lets the hold expire under a
            // continuous tone, and the release/re-attack sawtooth that
            // follows measures as bass THD.
            holdCounter = holdSamples
        }

        if attackCounter > 0 {
            currentGain += attackStep
            attackCounter -= 1
            if attackCounter == 0 || currentGain <= targetGain {
                currentGain = targetGain
                attackCounter = 0
                attackStep = 0.0
            }
        } else if holdCounter > 0 {
            holdCounter -= 1
        } else if currentGain < 1.0 {
            currentGain = releaseCoeff * currentGain + (1.0 - releaseCoeff) * 1.0
            targetGain = currentGain
            if currentGain > 0.99999 { currentGain = 1.0; targetGain = 1.0 }
        }
        let prevMin = Float(bitPattern: minGainSinceReadAtomic.load(ordering: .relaxed))
        if currentGain < prevMin {
            minGainSinceReadAtomic.store(currentGain.bitPattern, ordering: .relaxed)
        }
        return currentGain
    }

    /// Processes `frameCount` samples in-place, guaranteeing True-Peak <= the ceiling.
    @inline(__always)
    func processInPlace(buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        let ceiling = ceilingLinear
        let len = lookaheadLength

        for i in 0..<frameCount {
            let raw = buffer[i]
            let inputSample: Float = raw.isFinite ? raw : 0.0
            let tp = detector.processSample(inputSample)

            // Read delayed sample aligned with polyphase FIR centre
            let delayedSample = delayLine[writePos]
            delayLine[writePos] = inputSample
            writePos += 1
            if writePos >= len { writePos = 0 }

            let requiredGain: Float = (tp.isFinite && tp > ceiling) ? (ceiling / tp) : 1.0
            let out = delayedSample * stepGain(requiredGain: requiredGain)
            buffer[i] = out.isFinite ? out : 0.0
        }
    }

    /// Linked stereo processing: one gain trajectory (this limiter's
    /// state), driven per sample by the deeper of the two channels'
    /// required gains and applied to both, so limiting never shifts the
    /// stereo image. The partner contributes its detector and delay
    /// line; its gain state stays unused while linked.
    ///
    /// Used only in Linked channel mode. Stereo mode keeps independent
    /// limiters: asymmetric hearing compensation must never be ducked
    /// by the other ear.
    @inline(__always)
    func processLinkedPairInPlace(
        other: LegacyTruePeakLimiter,
        leftBuffer: UnsafeMutablePointer<Float>,
        rightBuffer: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        for i in 0..<frameCount {
            let rawLeft = leftBuffer[i]
            let rawRight = rightBuffer[i]
            let leftInput: Float = rawLeft.isFinite ? rawLeft : 0.0
            let rightInput: Float = rawRight.isFinite ? rawRight : 0.0
            let leftTP = detector.processSample(leftInput)
            let rightTP = other.detector.processSample(rightInput)

            // Read delayed samples aligned with polyphase FIR centre
            let leftDelayed = delayLine[writePos]
            delayLine[writePos] = leftInput
            writePos += 1
            if writePos >= lookaheadLength { writePos = 0 }

            let rightDelayed = other.delayLine[other.writePos]
            other.delayLine[other.writePos] = rightInput
            other.writePos += 1
            if other.writePos >= other.lookaheadLength { other.writePos = 0 }

            let leftRequired: Float = (leftTP.isFinite && leftTP > ceilingLinear) ? (ceilingLinear / leftTP) : 1.0
            let rightRequired: Float = (rightTP.isFinite && rightTP > other.ceilingLinear) ? (other.ceilingLinear / rightTP) : 1.0
            let gain = stepGain(requiredGain: min(leftRequired, rightRequired))

            let leftOut = leftDelayed * gain
            let rightOut = rightDelayed * gain
            leftBuffer[i] = leftOut.isFinite ? leftOut : 0.0
            rightBuffer[i] = rightOut.isFinite ? rightOut : 0.0
        }
    }
}
