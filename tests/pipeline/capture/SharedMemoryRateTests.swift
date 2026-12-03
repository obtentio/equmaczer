import AudioTransportAtomics
import CoreAudio
import Darwin
import XCTest
@testable import equmaczer

@MainActor
private final class RateService: SampleRateObserving {
    var rate: Double?
    init(_ rate: Double?) { self.rate = rate }
    func getActualSampleRate(deviceID: AudioDeviceID) -> Float64? { rate }
    func getNominalSampleRate(deviceID: AudioDeviceID) -> Float64? { rate }
    func observeSampleRateChanges(on deviceID: AudioDeviceID, handler: @escaping (Float64) -> Void) {}
    func stopObservingSampleRateChanges(on deviceID: AudioDeviceID) {}
    func getAvailableSampleRates(deviceID: AudioDeviceID) -> [AudioValueRange]? { nil }
}

final class SharedMemoryRateTests: XCTestCase {
    @MainActor
    func testStartFailsOnMismatchedOrUnacknowledgedDriverRateBeforeConnecting() {
        for (producer, output) in [(48000.0, 44100.0), (44100, 48000), (16000, 48000), (0, 48000)] {
            let service = RateService(producer == 0 ? nil : producer)
            let capture = DriverCapture(registry: DriverDeviceRegistry(), sampleRate: output, bufferSize: 256, sampleRateService: service)
            XCTAssertThrowsError(try capture.initialise(deviceID: 0)) { error in
                guard case HALIOError.sampleRateMismatch(let inputRate, let outputRate) = error else {
                    return XCTFail("Expected rate failure before connection, got \(error)")
                }
                XCTAssertEqual(inputRate, producer)
                XCTAssertEqual(outputRate, output)
            }
        }
    }

    func testDifferentRateHeaderIsNeverReadAsOutputRatePCMAndDelayedAcknowledgementRecovers() throws {
        for (producer, output) in [(48000.0, 44100.0), (44100, 48000), (16000, 48000)] {
            let capture = SharedMemoryCapture(expectedSampleRate: output)
            let path = try capture.create()
            defer { capture.disconnect() }
            let fd = open(path, O_RDWR)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            let size = SharedMemoryLayout.totalSize(channelCount: 2)
            let mapping = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)!
            XCTAssertNotEqual(mapping, MAP_FAILED)
            defer { munmap(mapping, size) }
            let samples = mapping.advanced(by: SharedMemoryLayout.Header.samplesOffset).assumingMemoryBound(to: Float.self)
            samples.update(repeating: 0.25, count: 512)
            audio_transport_initialize_f64(mapping, SharedMemoryLayout.Header.sampleRateOffset, producer)
            audio_transport_initialize_u32(mapping, SharedMemoryLayout.Header.frameCountOffset, 64)
            let left = UnsafeMutablePointer<Float>.allocate(capacity: 64)
            let right = UnsafeMutablePointer<Float>.allocate(capacity: 64)
            defer { left.deallocate(); right.deallocate() }
            left.initialize(repeating: -1, count: 64)
            right.initialize(repeating: -1, count: 64)
            let buffers = [left, right]
            XCTAssertNil(capture.readFramesIntoBuffers(destBuffers: buffers, maxFrames: 64))
            audio_transport_initialize_u32(mapping, SharedMemoryLayout.Header.writeIndexOffset, 64)
            XCTAssertNil(capture.readFramesIntoBuffers(destBuffers: buffers, maxFrames: 64))
            XCTAssertEqual(left[0], -1)
            XCTAssertEqual(right[0], -1)
            // A matching acknowledgement seeds a fresh read position, discarding old-rate backlog.
            audio_transport_initialize_f64(mapping, SharedMemoryLayout.Header.sampleRateOffset, output)
            XCTAssertEqual(capture.readFramesIntoBuffers(destBuffers: buffers, maxFrames: 64)?.frameCount, 0)
            audio_transport_initialize_u32(mapping, SharedMemoryLayout.Header.writeIndexOffset, 128)
            XCTAssertEqual(capture.readFramesIntoBuffers(destBuffers: buffers, maxFrames: 64)?.frameCount, 64)
            XCTAssertEqual(left[0], 0.25)
            // A later codec/rate change must close the gate again.
            audio_transport_initialize_f64(mapping, SharedMemoryLayout.Header.sampleRateOffset, producer)
            audio_transport_initialize_u32(mapping, SharedMemoryLayout.Header.writeIndexOffset, 192)
            XCTAssertNil(capture.readFramesIntoBuffers(destBuffers: buffers, maxFrames: 64))
        }
    }
}
