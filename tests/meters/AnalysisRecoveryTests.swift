import CoreAudio
import XCTest
@testable import equmaczer

final class AnalysisRecoveryTests: XCTestCase {
    func testLoudnessRecoversAfterEveryNonFiniteValueInEitherChannel() {
        for bad in [Float.nan, .infinity, -.infinity] {
            for channel in 0..<2 {
                let probe = LoudnessProbe()
                probe.configure(sampleRate: 8000)
                var left = [Float](repeating: 0.1, count: 800)
                var right = left
                if channel == 0 { left[17] = bad } else { right[17] = bad }
                left.withUnsafeBufferPointer { l in
                    right.withUnsafeBufferPointer { r in probe.feed(buffers: [l.baseAddress!, r.baseAddress!], frameCount: 800) }
                }
                let tone = (0..<800).map { Float(0.1 * sin(2 * Double.pi * 1000 * Double($0) / 8000)) }
                tone.withUnsafeBufferPointer { ptr in
                    for _ in 0..<24 { probe.feed(buffers: [ptr.baseAddress!, ptr.baseAddress!], frameCount: 800) }
                }
                let blocks = probe.drainBlocks()
                XCTAssertEqual(blocks.count, 22)
                XCTAssertTrue(blocks.allSatisfy { $0.isFinite && $0 >= 0 })
                XCTAssertNotNil(LoudnessMeter.gatedIntegratedLUFS(blockZ: blocks))
            }
        }
    }

    func testConcurrentHALInputAndOutputMeterScratchHaveIndependentOwnership() {
        let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 64)
        context.setMetersEnabled(true)
        for buffer in context.inputSampleBuffers { buffer.update(repeating: 0.125, count: 64) }
        let group = DispatchGroup()
        group.enter()
        DispatchQueue(label: "hal.meter.input").async {
            for _ in 0..<2000 { context.meterInput(frameCount: 64) }
            group.leave()
        }
        var output = [Float](repeating: 0.5, count: 64)
        output.withUnsafeMutableBufferPointer { ptr in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: 256, mData: ptr.baseAddress!))
            for _ in 0..<2000 { context.updateOutputMeters(from: &list, frameCount: 64) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(context.rmsSnapshot().input[0], 20 * log10(0.125), accuracy: 0.001)
        XCTAssertEqual(context.rmsSnapshot().output[0], 20 * log10(0.5), accuracy: 0.001)
    }
}
