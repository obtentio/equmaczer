import XCTest
@testable import equmaczer

final class AnalysisOptimisationTests: XCTestCase {
    func testReusedFFTScratchMatchesOriginalBitsAcrossRatesAndShortWindows() {
        for rate in [8000.0, 16000, 44100, 48000, 96000, 192000, 768000] {
            let old = LegacySpectrumAnalyzer(), new = SpectrumAnalyzer()
            old.configure(sampleRate: rate); new.configure(sampleRate: rate)
            for block in 0..<20 {
                let count = block % 3 == 0 ? 2048 : 256
                let tone = (0..<count).map { Float(sin(Double($0 + block * 256) * 0.131)) * 0.7 }
                tone.withUnsafeBufferPointer {
                    old.feed(buffers: [$0.baseAddress!], frameCount: count)
                    new.feed(buffers: [$0.baseAddress!], frameCount: count)
                }
                XCTAssertEqual(old.computeBands().map(\.bitPattern), new.computeBands().map(\.bitPattern))
            }
        }
    }

    func testSpectrumDemandDoesNotFeedHiddenQueueAndReseedsOnReappearance() {
        let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 2048, captureMode: .processTap)
        context.configureLoudness(sampleRate: 48000)
        for (channel, pointer) in context.inputSampleBuffers.enumerated() {
            for index in 0..<2048 { pointer[index] = Float(sin(Double(index) * 0.13)) * Float(channel + 1) * 0.2 }
        }
        for _ in 0..<100 { context.measureLoudnessOut(frameCount: 2048) }
        XCTAssertEqual(context.spectrumAnalyzer.droppedSampleCount, 0)
        XCTAssertEqual(context.spectrumAnalyzer.computeBands(), Array(repeating: -90, count: 48))
        XCTAssertFalse(context.loudnessDisplayProbe.drainBlocks().isEmpty)
        context.setSpectrumDemand(true)
        context.measureLoudnessOut(frameCount: 2048)
        let bands = context.spectrumAnalyzer.computeBands()
        XCTAssertGreaterThan(bands.max()!, -90)
        context.setSpectrumDemand(false)
        for _ in 0..<100 { context.measureLoudnessOut(frameCount: 2048) }
        context.setSpectrumDemand(true)
        XCTAssertEqual(context.spectrumAnalyzer.computeBands(), Array(repeating: -90, count: 48))
        context.measureLoudnessOut(frameCount: 2048)
        XCTAssertEqual(context.spectrumAnalyzer.computeBands(), bands)
    }

    func testLoudnessRingMatchesOriginalBitsThroughHourOverflowRestageAndReset() {
        let old = LegacyLoudnessMeter(), new = LoudnessMeter()
        for batch in 0..<50 {
            let count = batch < 40 ? 1000 : 1
            let display = (0..<count).map { index -> Double in
                let phase = (index + batch * 17) % 101
                return phase < 12 ? 0 : pow(10, Double(phase - 100) / 10)
            }
            let pre = display.map { $0 * 0.7 }, post = display.map { $0 * 1.3 }
            old.ingest(display: display, pre: pre, post: post)
            new.ingest(display: display, pre: pre, post: post)
            XCTAssertEqual(new.integratedLUFS?.bitPattern, old.integratedLUFS?.bitPattern)
            XCTAssertEqual(new.shortTermLUFS?.bitPattern, old.shortTermLUFS?.bitPattern)
            XCTAssertEqual(new.momentaryLUFS?.bitPattern, old.momentaryLUFS?.bitPattern)
            XCTAssertEqual(new.bypassDeltaDB?.bitPattern, old.bypassDeltaDB?.bitPattern)
            if batch == 43 {
                old.restage(preampDeltaDB: -2, absoluteSeedDB: -3)
                new.restage(preampDeltaDB: -2, absoluteSeedDB: -3)
            }
        }
        old.reset(); new.reset()
        XCTAssertEqual(new.integratedLUFS, old.integratedLUFS)
        XCTAssertEqual(new.bypassDeltaDB, old.bypassDeltaDB)
    }

    func testPostAndDisplayProbeHistoriesCannotBeAliasedAfterCompareOrRestage() {
        let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 800, captureMode: .processTap)
        context.configureLoudness(sampleRate: 8000)
        func feed(_ normal: Bool, _ phase: Int) {
            for pointer in context.inputSampleBuffers {
                for index in 0..<800 { pointer[index] = Float(sin(Double(index + phase * 800) * 0.17)) * 0.1 }
            }
            if normal {
                context.loudnessOutProbe.feed(buffers: context.inputSampleBuffers.map { UnsafePointer($0) }, frameCount: 800)
            }
            context.measureLoudnessOut(frameCount: 800)
        }
        for block in 0..<12 { feed(true, block) }
        XCTAssertEqual(context.loudnessOutProbe.drainBlocks(), context.loudnessDisplayProbe.drainBlocks())
        for block in 12..<17 { feed(false, block) }
        _ = context.loudnessDisplayProbe.drainBlocks()
        for block in 17..<23 { feed(true, block) }
        let post = context.loudnessOutProbe.drainBlocks(), display = context.loudnessDisplayProbe.drainBlocks()
        XCTAssertNotEqual(post.map(\.bitPattern), display.map(\.bitPattern))
        print("A6 compare divergence: post=\(post.first!), display=\(display.first!)")
        context.resetDeltaLoudness()
        for block in 23..<30 { feed(true, block) }
        XCTAssertNotEqual(context.loudnessOutProbe.drainBlocks().map(\.bitPattern), context.loudnessDisplayProbe.drainBlocks().map(\.bitPattern))
    }
}
