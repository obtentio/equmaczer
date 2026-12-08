import CoreAudio
import XCTest
@testable import equmaczer

final class FinalGainProtectionTests: XCTestCase {
    enum Path: CaseIterable { case single, mixer, hal }

    private func render(path: Path, mode: Int32, gainDB: Float, ceiling: Float,
                        linked: Bool = true, active: Bool = false, amplitude: Float = 0.8,
                        blocks: Int = 12) -> (samples: [Float], loudness: [Double]) {
        let frames = 256
        let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 256, limiterCeilingDBTP: ceiling)
        if path != .hal { context.useTapInputBuffers() }
        context.processingMode = mode
        context.setTargetOutputGain(AudioMath.dbToLinear(gainDB))
        context.configureLoudness(sampleRate: 48000)
        context.configureLimiters(sampleRate: 48000)
        context.setLimiterLinked(linked)
        if active {
            let c = SVFMath.calculateDecrampedSVF(type: .lowShelf, sampleRate: 48000, frequency: 200, q: 0.707, gain: 6)
            for chain in [context.leftEQChains[0], context.rightEQChains[0]] {
                chain.stageFullUpdate(coefficients: [c], bypassFlags: [false], activeBandCount: 1, layerBypass: false)
            }
        }
        if path == .mixer {
            let mixer = ChannelMixer(maxFrameCount: 256)
            mixer.setActive([.music])
            context.mixer = mixer
            context.mixerTapSlots = [mixer.slot(for: .music)]
        }
        var result: [Float] = []
        for block in 0..<blocks {
            let tone = (0..<frames).map { amplitude * Float(sin(2 * Double.pi * 1000 * Double(block * frames + $0) / 48000)) }
            var input = tone.flatMap { [$0, $0 * 0.5] }
            var output = [Float](repeating: 0, count: frames * 2)
            input.withUnsafeMutableBufferPointer { i in
                output.withUnsafeMutableBufferPointer { o in
                    var inABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: i.baseAddress!))
                    var outABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: o.baseAddress!))
                    switch path {
                    case .single: ProcessTapCapture.renderSingle(context: context, input: &inABL, output: &outABL)
                    case .mixer: ProcessTapCapture.renderMixer(context: context, input: &inABL, output: &outABL)
                    case .hal:
                        // HAL's client format is planar, with a separate buffer for each ear.
                        tone.withUnsafeBufferPointer { ptr in
                            for ring in context.ringBuffers { _ = ring.write(ptr.baseAddress!, count: frames) }
                        }
                        let bytes = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
                        let list = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 8).assumingMemoryBound(to: AudioBufferList.self)
                        defer { list.deallocate() }
                        list.pointee.mNumberBuffers = 2
                        let buffers = UnsafeMutableAudioBufferListPointer(list)
                        buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: o.baseAddress!)
                        buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: o.baseAddress!.advanced(by: frames))
                        XCTAssertEqual(RenderPipeline.renderOutput(context: context, output: list, frameCount: 256), noErr)
                    }
                }
            }
            // Collect one ear in chronological order for reconstruction.
            result += path == .hal ? Array(output.prefix(frames)) : stride(from: 0, to: output.count, by: 2).map { output[$0] }
        }
        return (result, context.loudnessDisplayProbe.drainBlocks())
    }

    func testEveryRenderPathLimitsAfterAllNormalModeGain() {
        for path in Path.allCases {
            for ceiling: Float in [-1, -2] {
                for gain: Float in [-36, 0, 12, 36] {
                    for linked in [false, true] {
                        for active in [false, true] {
                            let output = render(path: path, mode: 1, gainDB: gain, ceiling: ceiling, linked: linked, active: active).samples
                            let peak = output.map { abs($0) }.max()!
                            let detector = TruePeakDetector()
                            let truePeak = output.reduce(Float(0)) { max($0, detector.processSample($1)) }
                            XCTAssertLessThanOrEqual(peak, AudioMath.dbToLinear(ceiling) * 1.02, "\(path), gain \(gain)")
                            XCTAssertLessThanOrEqual(truePeak, AudioMath.dbToLinear(ceiling) * 1.02, "\(path), gain \(gain), reconstructed")
                        }
                    }
                }
            }
        }
    }

    func testBypassIsUnrestrictedAndCompareIsLimited() {
        for path in Path.allCases {
            let bypass = render(path: path, mode: 0, gainDB: 12, ceiling: -1).samples
            let compare = render(path: path, mode: 2, gainDB: 12, ceiling: -1).samples
            XCTAssertEqual(bypass.map { abs($0) }.max()!, 0.8, accuracy: 0.001)
            XCTAssertLessThanOrEqual(compare.map { abs($0) }.max()!, AudioMath.dbToLinear(-1) * 1.02, "\(path)")
        }
    }

    func testLoudnessMatchedCompareEqualsEQLUFSWithOutputGain() {
        let frames = 256
        let blocks = 700
        for path in Path.allCases {
            for outputGainDB: Float in [-6, 0, 6] {
                func makeContext(mode: Int32, matchLinear: Float = 1.0) -> RenderCallbackContext {
                    let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 256, limiterCeilingDBTP: -1)
                    if path != .hal { context.useTapInputBuffers() }
                    context.processingMode = mode
                    context.setTargetOutputGain(AudioMath.dbToLinear(outputGainDB))
                    context.setBypassMatchGain(linear: matchLinear)
                    context.configureLoudness(sampleRate: 48000)
                    context.configureLimiters(sampleRate: 48000)
                    let c = SVFMath.calculateDecrampedSVF(type: .parametric, sampleRate: 48000, frequency: 1000, q: 0.707, gain: 5)
                    for chain in [context.leftEQChains[0], context.rightEQChains[0]] {
                        chain.stageFullUpdate(coefficients: [c], bypassFlags: [false], activeBandCount: 1, layerBypass: false)
                    }
                    if path == .mixer {
                        let mixer = ChannelMixer(maxFrameCount: 256)
                        mixer.setActive([.music])
                        context.mixer = mixer
                        context.mixerTapSlots = [mixer.slot(for: .music)]
                    }
                    return context
                }

                func run(_ context: RenderCallbackContext) -> (display: [Double], pre: [Double], post: [Double]) {
                    for block in 0..<blocks {
                        let tone = (0..<frames).map { 0.04 * Float(sin(2 * Double.pi * 1000 * Double(block * frames + $0) / 48000)) }
                        var input = tone.flatMap { [$0, $0] }
                        var output = [Float](repeating: 0, count: frames * 2)
                        input.withUnsafeMutableBufferPointer { i in
                            output.withUnsafeMutableBufferPointer { o in
                                var inABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: i.baseAddress!))
                                var outABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: o.baseAddress!))
                                switch path {
                                case .single: ProcessTapCapture.renderSingle(context: context, input: &inABL, output: &outABL)
                                case .mixer: ProcessTapCapture.renderMixer(context: context, input: &inABL, output: &outABL)
                                case .hal:
                                    tone.withUnsafeBufferPointer { ptr in
                                        for ring in context.ringBuffers { _ = ring.write(ptr.baseAddress!, count: frames) }
                                    }
                                    let bytes = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
                                    let list = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 8).assumingMemoryBound(to: AudioBufferList.self)
                                    defer { list.deallocate() }
                                    list.pointee.mNumberBuffers = 2
                                    let buffers = UnsafeMutableAudioBufferListPointer(list)
                                    buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: o.baseAddress!)
                                    buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: o.baseAddress!.advanced(by: frames))
                                    XCTAssertEqual(RenderPipeline.renderOutput(context: context, output: list, frameCount: 256), noErr)
                                }
                            }
                        }
                    }
                    return (
                        context.loudnessDisplayProbe.drainBlocks(),
                        context.loudnessInProbe.drainBlocks(),
                        context.loudnessOutProbe.drainBlocks()
                    )
                }

                let eq = run(makeContext(mode: 1))
                let delta = LoudnessMeter.pairedDeltaDB(pre: eq.pre, post: eq.post)!
                let matchDB = MeterStore.bypassMatchDB(forDelta: delta)
                XCTAssertEqual(matchDB, 5.0, accuracy: 0.25, "\(path), outputGain \(outputGainDB)")

                let flat = run(makeContext(mode: 2, matchLinear: AudioMath.dbToLinear(Float(matchDB))))
                let eqLUFS = LoudnessMeter.gatedIntegratedLUFS(blockZ: eq.display)!
                let flatLUFS = LoudnessMeter.gatedIntegratedLUFS(blockZ: flat.display)!
                XCTAssertEqual(flatLUFS, eqLUFS, accuracy: 0.2, "\(path), outputGain \(outputGainDB)")
            }
        }
    }

    func testFinalLoudnessIncludesOutputGainInAllModes() {
        for path in Path.allCases {
            for mode: Int32 in [1, 2] {
                let unity = render(path: path, mode: mode, gainDB: 0, ceiling: -1, amplitude: 0.02, blocks: 120)
                let boosted = render(path: path, mode: mode, gainDB: 12, ceiling: -1, amplitude: 0.02, blocks: 120)
                let a = LoudnessMeter.gatedIntegratedLUFS(blockZ: unity.loudness)!
                let b = LoudnessMeter.gatedIntegratedLUFS(blockZ: boosted.loudness)!
                XCTAssertEqual(b - a, 12, accuracy: 0.05, "\(path), mode \(mode)")
            }
        }
    }
}
