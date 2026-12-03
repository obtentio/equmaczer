import XCTest
@testable import equmaczer

private final class AnalysisOwner<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

final class AnalysisOwnershipTests: XCTestCase {
    func testSpectrumFullQueueRetainsOwnedSamplesUntilReaderReleasesThem() {
        let analyzer = SpectrumAnalyzer()
        let reference = SpectrumAnalyzer()
        let tone = (0..<8192).map { Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / 48000)) }
        tone.withUnsafeBufferPointer {
            analyzer.feed(buffers: [$0.baseAddress!], frameCount: $0.count)
            reference.feed(buffers: [$0.baseAddress!], frameCount: $0.count)
        }
        let silence = [Float](repeating: 0, count: 32768)
        silence.withUnsafeBufferPointer { analyzer.feed(buffers: [$0.baseAddress!], frameCount: $0.count) }
        XCTAssertEqual(analyzer.droppedSampleCount, 32768)
        XCTAssertEqual(analyzer.computeBands(), reference.computeBands())
        // Once released, the producer can publish again.
        silence.withUnsafeBufferPointer { analyzer.feed(buffers: [$0.baseAddress!], frameCount: 8192) }
        XCTAssertLessThan(analyzer.computeBands()[27], reference.computeBands()[27])
    }

    func testSpectrumRetainsWindowTailAcrossSmallPublications() {
        let incremental = SpectrumAnalyzer()
        let reference = SpectrumAnalyzer()
        let tone = (0..<2304).map { Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / 48000)) }
        tone.withUnsafeBufferPointer { ptr in
            for analyzer in [incremental, reference] {
                analyzer.feed(buffers: [ptr.baseAddress!], frameCount: 2048)
                _ = analyzer.computeBands()
            }
            incremental.feed(buffers: [ptr.baseAddress!.advanced(by: 2048)], frameCount: 256)
            reference.feed(buffers: [ptr.baseAddress!.advanced(by: 256)], frameCount: 2048)
        }
        XCTAssertEqual(incremental.computeBands(), reference.computeBands())
    }

    func testLoudnessFullQueueDropsNewBlocksWithoutLappingReader() {
        let stalled = LoudnessProbe()
        let reference = LoudnessProbe()
        stalled.configure(sampleRate: 8000)
        reference.configure(sampleRate: 8000)
        let tone = (0..<800).map { Float(0.5 * sin(2 * Double.pi * 1000 * Double($0) / 8000)) }
        tone.withUnsafeBufferPointer { ptr in
            for _ in 0..<259 {
                stalled.feed(buffers: [ptr.baseAddress!], frameCount: ptr.count)
                reference.feed(buffers: [ptr.baseAddress!], frameCount: ptr.count)
            }
        }
        let expected = reference.drainBlocks()
        XCTAssertEqual(expected.count, 256)
        let silence = [Float](repeating: 0, count: 800)
        silence.withUnsafeBufferPointer { ptr in
            for _ in 0..<100 { stalled.feed(buffers: [ptr.baseAddress!], frameCount: ptr.count) }
        }
        XCTAssertEqual(stalled.droppedBlockCount, 100)
        XCTAssertEqual(stalled.drainBlocks(), expected)
        tone.withUnsafeBufferPointer { stalled.feed(buffers: [$0.baseAddress!], frameCount: $0.count) }
        XCTAssertEqual(stalled.drainBlocks().count, 1)
    }

    func testConcurrentOutputEnergyPublicationKeepsCoherentIntervalTotals() {
        let owner = AnalysisOwner(OutputEnergyProbe())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue(label: "energy.writer").async {
            let samples = [Float](repeating: 0.25, count: 64)
            samples.withUnsafeBufferPointer { ptr in
                for _ in 0..<10000 { owner.value.feed(left: ptr.baseAddress!, right: nil, frameCount: 64) }
            }
            group.leave()
        }
        var observations = 0
        for i in 0..<2000 {
            if let rms = owner.value.consumeRMSDB() {
                XCTAssertEqual(rms, 20 * log10(0.25), accuracy: 0.001)
                observations += 1
            }
            if i % 20 == 0 { Thread.sleep(forTimeInterval: 0.001) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        if let rms = owner.value.consumeRMSDB() {
            XCTAssertEqual(rms, 20 * log10(0.25), accuracy: 0.001)
            observations += 1
        }
        XCTAssertGreaterThan(observations, 0)
    }

    func testConcurrentAnalysisPublicationWithReaderStallsAndResets() {
        let spectrum = AnalysisOwner(SpectrumAnalyzer())
        let loudness = LoudnessProbe()
        loudness.configure(sampleRate: 8000)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue(label: "analysis.writer").async {
            let tone = (0..<800).map { Float(0.25 * sin(2 * Double.pi * 1000 * Double($0) / 8000)) }
            tone.withUnsafeBufferPointer { ptr in
                let buffers = [ptr.baseAddress!]
                for _ in 0..<4000 {
                    spectrum.value.feed(buffers: buffers, frameCount: ptr.count)
                    loudness.feed(buffers: buffers, frameCount: ptr.count)
                }
            }
            group.leave()
        }
        for i in 0..<200 {
            XCTAssertTrue(spectrum.value.computeBands().allSatisfy(\.isFinite))
            if i % 7 == 0 { loudness.reset() }
            XCTAssertTrue(loudness.drainBlocks().allSatisfy { $0.isFinite && $0 >= 0 })
            if i % 5 == 0 { Thread.sleep(forTimeInterval: 0.001) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
    }
}
