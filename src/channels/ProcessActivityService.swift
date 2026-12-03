import CoreAudio

@MainActor
protocol ProcessActivityProviding {
    func outputProcesses() -> [RunningAudioProcess]
    func inputBundleIDs() -> Set<String>
}

/// One snapshot per channel cadence, shared with the call-cliff observer.
@MainActor
struct ProcessActivityService: ProcessActivityProviding {
    func outputProcesses() -> [RunningAudioProcess] {
        ChannelController.runningProcesses(selector: kAudioProcessPropertyIsRunningOutput)
    }
    func inputBundleIDs() -> Set<String> { ChannelController.runningInputBundleIDs() }
}
