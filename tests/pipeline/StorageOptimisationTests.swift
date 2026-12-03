import Atomics
import RecordingAllocationProbe
import XCTest
@testable import equmaczer

private final class GrowingChain: @unchecked Sendable {
    let chain = EQChain(maxFrameCount: 64)
}

final class StorageOptimisationTests: XCTestCase {
    func testConcurrentControlSideGrowthPublishesOnlyInitialisedFilters() {
        let owner = GrowingChain()
        let done = ManagedAtomic<Bool>(false)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue(label: "filter.growth").async {
            for count in 1...64 {
                owner.chain.stageFullUpdate(coefficients: Array(repeating: .identity, count: count),
                    bypassFlags: Array(repeating: false, count: count), activeBandCount: count, layerBypass: false)
            }
            done.store(true, ordering: .releasing)
            group.leave()
        }
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0.25, count: 64)
        repeat {
            owner.chain.applyPendingUpdates()
            owner.chain.process(buffer: buffer, frameCount: 64)
            XCTAssertEqual(buffer[63], 0.25)
        } while !done.load(ordering: .acquiring)
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
    }

    func testFilterGrowthPublicationDoesNotAllocateOnTheRenderThread() throws {
        #if DEBUG
        throw XCTSkip("Shipping allocation assertion requires -c release")
        #else
        let chain = EQChain(maxFrameCount: 64)
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0.01, count: 64)
        for count in [1, 10, 64] {
            chain.stageFullUpdate(coefficients: Array(repeating: .identity, count: count),
                bypassFlags: Array(repeating: false, count: count), activeBandCount: count, layerBypass: false)
            XCTAssertTrue(recording_allocations_begin())
            chain.applyPendingUpdates()
            var callback = 0
            while callback < 10_000 {
                chain.process(buffer: buffer, frameCount: 64)
                callback += 1
            }
            let allocations = recording_allocations_end()
            XCTAssertEqual(allocations, 0, "\(count) prepared filters")
            print("A3 first publication + 10,000 callbacks, bands=\(count), allocations=\(allocations)")
        }
        #endif
    }

    func testMixerAllocatesOnlyAssignedAppsAndRetainsSixteenAppCapability() {
        for count in [0, 1, 4, 16, 20] {
            let assignments = (0..<count).map { ChannelTapAssignment(channel: .music, objectIDs: [], bundleID: "app.\($0)") }
            let mixer = ChannelMixer(maxFrameCount: 64, appAssignments: assignments)
            XCTAssertEqual(mixer.slots.count, 4 + min(count, 16))
            mixer.activate(assignments: assignments)
            let samples = [Float](repeating: 0.01, count: 64)
            samples.withUnsafeBufferPointer { pointer in
                for slot in mixer.slots where slot.bundleID != nil {
                    slot.write(left: pointer.baseAddress!, right: pointer.baseAddress!, frameCount: 64)
                }
            }
            mixer.process(frameCount: 64)
            var sum: Float = 0
            for _ in 0..<min(count, 16) { sum += 0.01 }
            XCTAssertEqual(mixer.output(0)[63].bitPattern, sum.bitPattern)
        }
    }

    func testRouteMembershipOmitsUnusedChannelSlotsWithoutChangingTapOrder() {
        let assignments = (0..<16).map { ChannelTapAssignment(channel: .calls, objectIDs: [], bundleID: "app.\($0)") }
        let mixer = ChannelMixer(maxFrameCount: 64, appAssignments: assignments, channels: [.music])
        XCTAssertEqual(mixer.slots.count, 17)
        XCTAssertEqual(mixer.slots.first?.channel, .music)
        XCTAssertEqual(mixer.slots.dropFirst().compactMap(\.bundleID), assignments.compactMap(\.bundleID))
        mixer.setActive([.calls])
        mixer.process(frameCount: 64)
        XCTAssertEqual(mixer.output(0)[0], 0)
    }

    func testControlSideFilterGrowthAndSharedWorkspaceMatchOriginalBits() {
        let workspace = EQWorkspace(maxFrameCount: 16384)
        let chain = EQChain(maxFrameCount: 16384, workspace: workspace)
        let old = LegacyEQChain(maxFrameCount: 16384)
        for bands in [0, 1, 10, 64, 4, 64] {
            let coefficients = (0..<bands).map { index in
                SVFMath.calculateDecrampedSVF(type: .parametric, sampleRate: 48000,
                    frequency: 30 * pow(500, Double(index) / Double(max(1, bands - 1))), q: 1.4,
                    gain: index % 2 == 0 ? 0.5 : -0.5)
            }
            let flags = Array(repeating: false, count: bands)
            chain.stageFullUpdate(coefficients: coefficients, bypassFlags: flags, activeBandCount: bands, layerBypass: false)
            old.stageFullUpdate(coefficients: coefficients, bypassFlags: flags, activeBandCount: bands, layerBypass: false)
            chain.applyPendingUpdates(); old.applyPendingUpdates()
            for frames in [1, 255, 4097, 16384] {
                var actual = (0..<frames).map { Float(sin(Double($0) * 0.071)) * 0.1 }, expected = actual
                actual.withUnsafeMutableBufferPointer { chain.process(buffer: $0.baseAddress!, frameCount: UInt32(frames)) }
                expected.withUnsafeMutableBufferPointer { old.process(buffer: $0.baseAddress!, frameCount: UInt32(frames)) }
                XCTAssertEqual(actual.map(\.bitPattern), expected.map(\.bitPattern))
            }
        }
    }

    func testOnlyHALInputOwnsCrossCallbackTransportAndRecordingStorageIsOptional() {
        for mode in [CaptureMode.halInput, .processTap, .sharedMemory] {
            let context = RenderCallbackContext(inputHALUnit: nil, channelCount: 2, maxFrameCount: 16384,
                captureMode: mode, recordingEnabled: false)
            XCTAssertEqual(context.ringBuffers.count, mode == .halInput ? 2 : 0)
            XCTAssertEqual(context.recordingFeed.capacity, 0)
            XCTAssertEqual(context.outputBufferPointers.count, 2)
            for frames: UInt32 in [1, 64, 256, 4097, 16384] {
                context.processEQ(frameCount: frames)
            }
        }
    }
}
