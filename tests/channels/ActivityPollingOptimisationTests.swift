import XCTest
@testable import equmaczer

@MainActor
private final class ActivityFixture: ProcessActivityProviding {
    var output: [RunningAudioProcess] = []
    var input: Set<String> = []
    var outputReads = 0
    var inputReads = 0
    func outputProcesses() -> [RunningAudioProcess] { outputReads += 1; return output }
    func inputBundleIDs() -> Set<String> { inputReads += 1; return input }
}

@MainActor
private final class PollCounter { var count = 0 }

@MainActor
final class ActivityPollingOptimisationTests: XCTestCase {
    func testSharedSnapshotKeepsTwoPollDwellAndImmediateEditsDoNotNotifyCliff() {
        let defaults = UserDefaults(suiteName: "activity-poll-\(UUID())")!
        let store = EqumaczerStore(persistence: AppStatePersistence(storage: defaults),
            channelStore: ChannelStore(defaults: defaults), startAutomation: false)
        let fixture = ActivityFixture()
        let channels = ChannelController(eqConfiguration: store.eqConfiguration,
            routingCoordinator: store.routingCoordinator, store: ChannelStore(defaults: defaults), activity: fixture)
        channels.assign(bundleID: "test.music", to: .music)
        channels.assign(bundleID: "test.calls", to: .calls)
        var snapshots: [([String], Set<String>)] = []
        channels.onActivityPoll = { snapshots.append(($0, $1)) }
        fixture.output = [RunningAudioProcess(objectID: 0, processID: -1, bundleID: "test.music")]
        let initialReads = fixture.outputReads
        channels.pollActivity()
        XCTAssertNil(channels.activeChannel)
        channels.pollActivity()
        XCTAssertEqual(channels.activeChannel, .music)
        fixture.output = [RunningAudioProcess(objectID: 0, processID: -1, bundleID: "test.calls")]
        channels.pollActivity()
        XCTAssertEqual(channels.activeChannel, .music)
        channels.pollActivity()
        XCTAssertEqual(channels.activeChannel, .calls)
        XCTAssertEqual(fixture.outputReads - initialReads, 4)
        XCTAssertEqual(snapshots.count, 4)
        channels.assign(bundleID: "test.calls", to: .film)
        XCTAssertEqual(channels.activeChannel, .film)
        XCTAssertEqual(snapshots.count, 4)
    }

    func testOneClockDeliversBothObserversWithoutAnExtraStartupPoll() async throws {
        let defaults = UserDefaults(suiteName: "activity-clock-\(UUID())")!
        let store = EqumaczerStore(persistence: AppStatePersistence(storage: defaults),
            channelStore: ChannelStore(defaults: defaults), startAutomation: false)
        let fixture = ActivityFixture()
        let channels = ChannelController(eqConfiguration: store.eqConfiguration,
            routingCoordinator: store.routingCoordinator, store: ChannelStore(defaults: defaults), activity: fixture)
        let oldCliff = PollCounter()
        // The exact removed 2.5 s timer, observed alongside the retained clock.
        let oldTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { _ in
            Task { @MainActor in oldCliff.count += 1 }
        }
        defer { oldTimer.invalidate() }
        var notifications = 0
        channels.onActivityPoll = { _, _ in notifications += 1 }
        channels.start()
        defer { channels.stop() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(notifications, 0)
        let initial = fixture.outputReads
        try await Task.sleep(for: .milliseconds(5100))
        XCTAssertEqual(notifications, 2)
        XCTAssertEqual(oldCliff.count, 2)
        XCTAssertEqual(fixture.outputReads - initial, 2)
        print("A4 measured 5.1 s: new=\(notifications) expiries; old=\(notifications + oldCliff.count) expiries (retained clock + original independent timer)")
    }
}
