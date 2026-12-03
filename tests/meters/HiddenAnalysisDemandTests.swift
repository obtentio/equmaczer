import CoreAudio
import XCTest
@testable import equmaczer

@MainActor
private final class MeterPipeline: MeterProviding {
    let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 256)
    var visualDemand = false
    var proofDemand = false
    var spectrumDemand = false
    var loudnessRestageCount: UInt64 { 0 }
    func setMetersEnabled(_ enabled: Bool) { visualDemand = enabled; context.setMetersEnabled(enabled) }
    func setProcessingProofMeterDemand(_ enabled: Bool) { proofDemand = enabled; context.setProcessingProofMeterDemand(enabled) }
    func currentMeters() -> LevelMeterSnapshot {
        let peak = context.meterSnapshot(), rms = context.rmsSnapshot()
        return LevelMeterSnapshot(inputDB: peak.input, outputDB: peak.output, inputRmsDB: rms.input, outputRmsDB: rms.output)
    }
    func setSpectrumDemand(_ enabled: Bool) { spectrumDemand = enabled; context.setSpectrumDemand(enabled) }
    func spectrumBands() -> [Float] { [] }
    func limiterGainReductionDB() -> [Float] { [0, 0] }
    func drainLoudnessBlocks() -> (display: [Double], pre: [Double], post: [Double]) { ([], [], []) }
    func setBypassMatchGain(linear: Float) {}
}

final class HiddenAnalysisDemandTests: XCTestCase {
    private func render(_ context: RenderCallbackContext, level: Float) {
        context.useTapInputBuffers()
        context.processingMode = 0
        var input = [Float](repeating: level, count: 512)
        var output = [Float](repeating: 0, count: 512)
        input.withUnsafeMutableBufferPointer { i in
            output.withUnsafeMutableBufferPointer { o in
                var source = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 2048, mData: i.baseAddress!))
                var destination = source
                destination.mBuffers.mData = UnsafeMutableRawPointer(o.baseAddress!)
                ProcessTapCapture.renderSingle(context: context, input: &source, output: &destination)
            }
        }
    }

    @MainActor
    func testDoseTracksEnergyWithBothWindowsClosedWithoutVisualMeterDemand() {
        let pipeline = MeterPipeline()
        let meters = MeterStore()
        meters.setRenderPipeline(pipeline)
        defer { meters.setRenderPipeline(nil) }
        XCTAssertFalse(pipeline.visualDemand)
        XCTAssertFalse(pipeline.spectrumDemand)
        render(pipeline.context, level: 0.01)
        let quiet = pipeline.context.consumeDoseRMSDB()!
        render(pipeline.context, level: 0.5)
        let loud = pipeline.context.consumeDoseRMSDB()!
        XCTAssertEqual(quiet, -40, accuracy: 0.01)
        XCTAssertEqual(loud, 20 * log10(0.5), accuracy: 0.01)
        let doseQuiet = DoseMath.doseFraction(levelDBA: Double(quiet) + 100, durationSeconds: 2)
        let doseLoud = DoseMath.doseFraction(levelDBA: Double(loud) + 100, durationSeconds: 2)
        XCTAssertGreaterThan(doseLoud / doseQuiet, 1000)
        render(pipeline.context, level: 0)
        XCTAssertEqual(pipeline.context.consumeDoseRMSDB()!, -90)
        XCTAssertNil(pipeline.context.consumeDoseRMSDB(), "stopped callbacks must not repeat old exposure")
        XCTAssertFalse(pipeline.visualDemand)
        XCTAssertEqual(pipeline.context.meterSnapshot().output, [-90, -90])
    }

    @MainActor
    func testHiddenSignalChangesAccumulateTheRealDoseAndEnergyAcrossTicks() {
        let name = "hidden-dose-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let dose = DoseController(store: DoseStore(defaults: defaults))
        let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 256)
        context.setMetersEnabled(false)
        dose.levelProvider = { context.consumeDoseRMSDB().map { (Double($0), 0) } }
        let now = Date()
        dose.sample(at: now)
        render(context, level: 0.01)
        dose.sample(at: now.addingTimeInterval(2))
        let quiet = dose.weeklyPercent
        render(context, level: 0.5)
        dose.sample(at: now.addingTimeInterval(4))
        let loud = dose.weeklyPercent - quiet
        XCTAssertGreaterThan(loud / quiet, 1000)
        let held = dose.weeklyPercent
        dose.sample(at: now.addingTimeInterval(6))
        XCTAssertEqual(dose.weeklyPercent, held, "no fresh audio must not repeat exposure")
        // Both callbacks contribute energy, even though the latest one is silence.
        render(context, level: 0.5)
        render(context, level: 0)
        XCTAssertEqual(context.consumeDoseRMSDB()!, 10 * log10(0.125), accuracy: 0.001)
        XCTAssertEqual(context.meterSnapshot().output, [-90, -90])
    }

    @MainActor
    func testSettingsProofOwnsRMSDemandWithoutEnablingVisualMetersOrStartupProbe() {
        let pipeline = MeterPipeline()
        let meters = MeterStore()
        meters.setProcessingProofDemand(true)
        meters.setRenderPipeline(pipeline)
        defer { meters.setRenderPipeline(nil) }
        render(pipeline.context, level: 0.25)
        meters.refreshProcessingProof()
        XCTAssertEqual(meters.proofInputRMSDB, 20 * log10(0.25), accuracy: 0.01)
        XCTAssertEqual(meters.proofOutputRMSDB, 20 * log10(0.25), accuracy: 0.01)
        XCTAssertTrue(pipeline.proofDemand)
        XCTAssertFalse(pipeline.visualDemand)
        meters.setProcessingProofDemand(false)
        render(pipeline.context, level: 0.1)
        meters.refreshProcessingProof()
        XCTAssertEqual(meters.proofInputRMSDB, 20 * log10(0.25), accuracy: 0.01)
        XCTAssertFalse(pipeline.proofDemand)
        // Closing Settings must not cancel startup's independent liveness demand.
        pipeline.context.setMeterProbe(true)
        render(pipeline.context, level: 0.1)
        meters.refreshProcessingProof()
        XCTAssertEqual(meters.proofInputRMSDB, -20, accuracy: 0.01)
    }
}
