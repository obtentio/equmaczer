// equmaczer — modified by obtentio, 2026. Based on work Copyright (C) Christophe Knage and contributors. Licensed under the GNU GPL v3 (see LICENSE).
import AudioToolbox
import CoreAudio
import os.log

/// File-level logger for audio-thread diagnostics (avoids @MainActor isolation on class static properties).
private let audioThreadLogger = Logger(subsystem: "com.obtentio.equmaczer", category: "RenderCallback")

struct LevelMeterSnapshot {
    let inputDB: [Float]
    let outputDB: [Float]
    let inputRmsDB: [Float]
    let outputRmsDB: [Float]

    static let silent = LevelMeterSnapshot(
        inputDB: Array(repeating: -90, count: 2),
        outputDB: Array(repeating: -90, count: 2),
        inputRmsDB: Array(repeating: -90, count: 2),
        outputRmsDB: Array(repeating: -90, count: 2)
    )
}

/// Coordinates audio flow from HAL input through custom biquad EQ to HAL output.
/// Uses two separate HAL audio units: one for input (capture) and one for output (playback).
/// Audio flows through a ring buffer to decouple the two device clocks.
///
/// Architecture (standard mode):
/// ```
/// [Driver] → [Input HAL] → [Input Callback] → [Ring Buffer]
///                                                    ↓
/// [Output Callback] ← reads ← [Ring Buffer]
///        ↓
/// [Custom Biquad EQ] (per-channel, per-layer EQChain)
///        ↓
/// [Output HAL] → [Speakers]
/// ```
///
/// Architecture (shared memory mode):
/// ```
/// [Driver] → [DriverCapture] → [Ring Buffer]
///                                     ↓
/// [Output Callback] ← reads ← [Ring Buffer]
///        ↓
/// [Custom Biquad EQ] (per-channel, per-layer EQChain)
///        ↓
/// [Output HAL] → [Speakers]
/// ```
@MainActor
final class RenderPipeline: MeterProviding {
    // MARK: - Properties

    /// HAL manager for input (capture from BlackHole or other input device).
    /// Only used in standard capture mode.
    private var inputHALManager: HALIOManager?

    /// HAL manager for output (playback to speakers or other output device).
    private var outputHALManager: HALIOManager?

    /// Driver capture for reading driver buffer via shared memory.
    /// Only used in shared memory capture mode.
    private var driverCapture: DriverCapture?

    /// Process tap capture (tap + aggregate device owns input and
    /// output). Only used in process tap capture mode.
    private var processTapCapture: ProcessTapCapture?
    var recordingConfiguration = RecordingConfiguration()
    func updateRecordingFeed(enabled: Bool, includeMic: Bool) {
        callbackContext?.recordingFeed.enabled.store(enabled, ordering: .releasing)
        callbackContext?.recordingFeed.includeMic.store(includeMic, ordering: .releasing)
    }
    var channelTapAssignments: [ChannelTapAssignment] = []
    var channelMixer: ChannelMixer? { processTapCapture?.usesMixer == true ? callbackContext?.mixer : nil }
    var tappedProcessObjectIDs: [AudioObjectID]? { processTapCapture?.tappedProcessObjectIDs }
    var failedMixerChannels: Set<AudioChannel> { processTapCapture?.failedChannels ?? [] }

    /// Output device ID captured at configure time (the process tap
    /// backend needs it at start; the HAL managers own it otherwise).
    private var configuredOutputDeviceID: AudioDeviceID = 0

    /// Driver registry for shared memory capture.
    private weak var driverRegistry: DriverDeviceRegistry?

    /// Current capture mode.
    private var captureMode: CaptureMode = .halInput

    /// Input frames actually received by this pipeline's capture
    /// source. Sampled by the capture liveness watchdog.
    var inputFramesReceived: UInt64 {
        callbackContext?.inputFramesReceived ?? 0
    }

    /// The capture mode this pipeline was configured with.
    var activeCaptureMode: CaptureMode { captureMode }

    private let eqConfiguration: EQConfiguration
    private let logger = Logger(subsystem: "com.obtentio.equmaczer", category: "RenderPipeline")

    /// Current sample rate for coefficient calculations.
    private var currentSampleRate: Double = 48000.0

    /// Whether the render pipeline is currently running.
    /// Marked nonisolated(unsafe) for access from deinit.
    private nonisolated(unsafe) var isRunning: Bool = false

    /// The callback context, retained while running.
    /// Marked nonisolated(unsafe) for access from the audio thread.
    private nonisolated(unsafe) var callbackContext: RenderCallbackContext?

    /// Most recent meter snapshot from the audio thread.
    private nonisolated(unsafe) var latestMeters: LevelMeterSnapshot = .silent

    /// Maximum frames per render callback.
    /// See AudioConstants.maxFrameCount for rationale.
    private let maxFrameCount: UInt32 = AudioConstants.maxFrameCount
    
    /// Ring buffer capacity in samples per channel.
    /// See AudioConstants.ringBufferCapacity for rationale.
    private let ringBufferCapacity: Int = AudioConstants.ringBufferCapacity

    // MARK: - Static Logging (for audio thread)

    /// Input callback counter for periodic logging.
    private nonisolated(unsafe) static var inputCallCount: UInt64 = 0

    /// Output callback counter for periodic logging.
    private nonisolated(unsafe) static var outputCallCount: UInt64 = 0

    /// Whether thread priority has been verified (one-time check).
    private nonisolated(unsafe) static var hasCheckedThreadPriority: Bool = false


    // MARK: - Initialization

    private let limiterCeilingDBTP: Float

    /// Creates a new render pipeline with its transport-specific ceiling.
    init(eqConfiguration: EQConfiguration, limiterCeilingDBTP: Float = AudioConstants.limiterCeilingDBTP) {
        self.limiterCeilingDBTP = limiterCeilingDBTP
        self.eqConfiguration = eqConfiguration
    }

    deinit {
        // Perform synchronous cleanup directly since we can't call actor-isolated methods.
        // The HAL managers' deinit will handle stopping the audio units.
        callbackContext = nil
    }

    // MARK: - Configuration

    /// Configures the render pipeline with the specified input and output devices.
    /// Creates two separate HAL managers: one for input-only and one for output-only.
    /// - Parameters:
    ///   - inputDeviceID: The Core Audio device ID for audio input (e.g., BlackHole).
    ///   - outputDeviceID: The Core Audio device ID for audio output (e.g., speakers).
    ///   - captureMode: The capture mode (standard uses HAL input, shared memory reads from driver).
    ///   - driverRegistry: The driver registry (required for shared memory capture).
    /// - Returns: Success or an error describing the failure.
    func configure(
        inputDeviceID: AudioDeviceID,
        outputDeviceID: AudioDeviceID,
        captureMode: CaptureMode = .halInput,
        driverRegistry: DriverDeviceRegistry? = nil
    ) -> Result<Void, HALIOError> {
        logger.info("Configuring pipeline: input=\(inputDeviceID), output=\(outputDeviceID), captureMode=\(captureMode.displayName)")

        // Store capture mode and registry
        self.captureMode = captureMode
        self.driverRegistry = driverRegistry
        self.configuredOutputDeviceID = outputDeviceID

        // Clean up any existing managers
        inputHALManager = nil
        outputHALManager = nil
        driverCapture = nil
        processTapCapture = nil

        // Create and configure the input HAL manager (standard mode only)
        if captureMode == .halInput {
            let inputManager = HALIOManager(mode: .inputOnly)
            if case .failure(let error) = inputManager.configure(deviceID: inputDeviceID) {
                logger.error("Input HAL configuration failed: \(error.localizedDescription)")
                return .failure(error)
            }
            inputHALManager = inputManager
        } else if captureMode == .sharedMemory {
            // Shared memory mode: validate driver registry
            guard let registry = driverRegistry else {
                logger.error("Shared memory capture requires driver registry")
                return .failure(.unitNotAvailable)
            }
            self.driverRegistry = registry
        }
        // Process tap mode needs no driver registry and no input unit:
        // the tap + aggregate device replaces both HAL units at start.

        // Create and configure the output HAL manager (output-only mode)
        let outputManager = HALIOManager(mode: .outputOnly)
        if case .failure(let error) = outputManager.configure(deviceID: outputDeviceID) {
            logger.error("Output HAL configuration failed: \(error.localizedDescription)")
            inputHALManager = nil
            return .failure(error)
        }
        outputHALManager = outputManager

        // Validate sample rates match between input and output
        if case .failure(let error) = validateFormats() {
            inputHALManager = nil
            outputHALManager = nil
            return .failure(error)
        }

        logger.info("Pipeline configured successfully")
        return .success(())
    }

    /// Validates that input and output formats are compatible.
    private func validateFormats() -> Result<Void, HALIOError> {
        guard let outputManager = outputHALManager else {
            return .failure(.unitNotAvailable)
        }

        // Get output format (always needed)
        guard case .success(let outputFormat) = outputManager.getClientFormat() else {
            return .failure(.formatQueryFailed(0))
        }

        logger.info("Output format: \(outputFormat.mSampleRate) Hz, \(outputFormat.mChannelsPerFrame) ch")

        // For standard mode, validate input format matches output
        if captureMode == .halInput {
            guard let inputManager = inputHALManager else {
                return .failure(.unitNotAvailable)
            }

            guard case .success(let inputFormat) = inputManager.getClientFormat() else {
                return .failure(.formatQueryFailed(0))
            }

            logger.info("Input format: \(inputFormat.mSampleRate) Hz, \(inputFormat.mChannelsPerFrame) ch")

            // Check sample rates - they must match for our pipeline
            if inputFormat.mSampleRate != outputFormat.mSampleRate {
                logger.error("Sample rate mismatch: input=\(inputFormat.mSampleRate), output=\(outputFormat.mSampleRate)")
                return .failure(.sampleRateMismatch(
                    inputRate: inputFormat.mSampleRate,
                    outputRate: outputFormat.mSampleRate
                ))
            }

            // Check channel counts - warn but allow mismatch
            if inputFormat.mChannelsPerFrame != outputFormat.mChannelsPerFrame {
                logger.warning("Channel count mismatch: input=\(inputFormat.mChannelsPerFrame), output=\(outputFormat.mChannelsPerFrame)")
            }

            logger.info("Format validation passed: \(inputFormat.mSampleRate) Hz, \(inputFormat.mChannelsPerFrame) ch")
        } else {
            // Shared memory mode: driver outputs stereo, so we expect 2 channels
            logger.info("Format validation passed (shared memory): \(outputFormat.mSampleRate) Hz, \(outputFormat.mChannelsPerFrame) ch")
        }

        return .success(())
    }

    // MARK: - Lifecycle

    /// Starts the render pipeline.
    /// - Returns: Success or an error describing the failure.
    func start() -> Result<Void, HALIOError> {
        guard !isRunning else {
            logger.info("Pipeline already running")
            return .success(())
        }

        guard let outputManager = outputHALManager else {
            logger.error("Cannot start: output HAL manager not configured")
            return .failure(.unitNotAvailable)
        }

        // For standard mode, also require input manager
        if captureMode == .halInput {
            guard inputHALManager != nil else {
                logger.error("Cannot start: input HAL manager not configured")
                return .failure(.unitNotAvailable)
            }
        }

        logger.info("Starting render pipeline (\(self.captureMode.displayName) mode)...")

        // Get the format from the appropriate source
        // Standard mode: input HAL manager format (matches driver output)
        // Shared memory mode: driver always outputs stereo (2 channels)
        //   We must use stereo for processing, even if output device has more channels.
        //   The output HAL will handle channel mapping automatically.
        let streamFormat: AudioStreamBasicDescription
        if captureMode == .halInput, let inputManager = inputHALManager {
            guard case .success(let format) = inputManager.getClientFormat() else {
                return .failure(.formatQueryFailed(0))
            }
            streamFormat = format
        } else {
            guard case .success(let outputFormat) = outputManager.getClientFormat() else {
                return .failure(.formatQueryFailed(0))
            }

            // Shared memory mode: driver outputs stereo, force processing to stereo
            // regardless of output device channel count
            streamFormat = AudioStreamBasicDescription(
                mSampleRate: outputFormat.mSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,  // Always stereo for shared memory capture
                mBitsPerChannel: 32,
                mReserved: 0
            )
        }

        logger.info("Processing format: \(streamFormat.mSampleRate) Hz, \(streamFormat.mChannelsPerFrame) ch")

        // Store sample rate for coefficient calculations
        currentSampleRate = streamFormat.mSampleRate

        // Create the callback context with ring buffers and EQ chains
        // For shared memory mode, inputHALUnit is nil (no input callback)
        let inputHALUnit: AudioComponentInstance? = captureMode == .halInput
            ? inputHALManager?.unsafeAudioUnit
            : nil

        let context = RenderCallbackContext(
            inputHALUnit: inputHALUnit,
            channelCount: streamFormat.mChannelsPerFrame,
            maxFrameCount: maxFrameCount,
            ringBufferCapacity: ringBufferCapacity,
            limiterCeilingDBTP: limiterCeilingDBTP,
            captureMode: captureMode,
            recordingEnabled: captureMode == .processTap && recordingConfiguration.enabled
        )

        context.recordingConfiguration = recordingConfiguration

        // Apply initial gains from EQConfiguration (atomically)
        // Input gain is the effective gain: user gain plus auto-preamp.
        let inputGainLinear = AudioMath.dbToLinear(eqConfiguration.effectiveInputGainDB)
        let outputGainLinear = AudioMath.dbToLinear(eqConfiguration.outputGain)
        context.setTargetInputGain(inputGainLinear)
        context.setTargetOutputGain(outputGainLinear)
        // Soft start: ramp output gain from 0 to target over 4 seconds to prevent
        // speaker-damaging transients when routing starts with high gain configured.
        // Input gain is set to 0 for the first callback but ramps normally after that.
        context.startSoftStart(sampleRate: currentSampleRate, targetOutputGain: outputGainLinear)
        context.inputGainLinear = 0
        context.configureLoudness(sampleRate: currentSampleRate)
        context.configureLimiters(sampleRate: currentSampleRate)
        context.setLimiterLinked(eqConfiguration.channelMode == .linked)

        // Undo stack: each successful step appends its cleanup closure.
        // On failure, the defer block unwinds in reverse order.
        // On success, removeAll() prevents unwind (stop() handles teardown).
        var undoStack: [() -> Void] = []
        defer {
            undoStack.reversed().forEach { $0() }
        }

        callbackContext = context
        undoStack.append { [self] in self.callbackContext = nil }
        latestMeters = .silent

        let contextPtr = UnsafeMutableRawPointer(
            Unmanaged.passUnretained(context).toOpaque()
        )

        // Register input callback (standard mode)
        if captureMode == .halInput {
            guard let inputManager = inputHALManager else {
                return .failure(.unitNotAvailable)
            }

            if case .failure(let error) = inputManager.setInputCallback(
                Self.inputRenderCallback,
                context: contextPtr
            ) {
                logger.error("Failed to register input callback: \(error.localizedDescription)")
                return .failure(error)
            }
            undoStack.append { _ = inputManager.clearInputCallback() }
        }

        // Register output callback (not in process tap mode: the
        // aggregate device's IOProc drives the context directly)
        if captureMode != .processTap {
            if case .failure(let error) = outputManager.setOutputRenderCallback(
                Self.outputRenderCallback,
                context: contextPtr
            ) {
                logger.error("Failed to register output callback: \(error.localizedDescription)")
                return .failure(error)
            }
            undoStack.append { _ = outputManager.clearOutputRenderCallback() }
        }

        // Initialise HAL units
        if captureMode == .halInput {
            guard let inputManager = inputHALManager else {
                return .failure(.unitNotAvailable)
            }

            if case .failure(let error) = inputManager.initialise() {
                logger.error("Failed to initialise input HAL unit: \(error.localizedDescription)")
                return .failure(error)
            }
            undoStack.append { inputManager.uninitialise() }
        }

        if captureMode != .processTap {
            if case .failure(let error) = outputManager.initialise() {
                logger.error("Failed to initialise output HAL unit: \(error.localizedDescription)")
                return .failure(error)
            }
            undoStack.append { outputManager.uninitialise() }
        }

        // Start input HAL unit (standard mode)
        if captureMode == .halInput {
            guard let inputManager = inputHALManager else {
                return .failure(.unitNotAvailable)
            }

            if case .failure(let error) = inputManager.start() {
                logger.error("Failed to start input HAL unit: \(error.localizedDescription)")
                return .failure(error)
            }
            undoStack.append { _ = inputManager.stop() }
        }

        // Start output HAL unit — this triggers driver IO (shared memory becomes available)
        // Skipped in process tap mode: the aggregate device is the output.
        if captureMode != .processTap {
            if case .failure(let error) = outputManager.start() {
                logger.error("Failed to start output HAL unit: \(error.localizedDescription)")
                return .failure(error)
            }
            undoStack.append { _ = outputManager.stop() }
        }

        // Shared memory mode: initialise capture after output unit starts
        // Shared memory is only available after driver IO starts.
        if captureMode == .sharedMemory {
            guard let registry = driverRegistry else {
                logger.error("Shared memory capture requires driver registry")
                return .failure(.unitNotAvailable)
            }

            guard let deviceID = registry.deviceID else {
                logger.error("Driver device not found")
                return .failure(.unitNotAvailable)
            }

            let capture = DriverCapture(
                registry: registry,
                sampleRate: streamFormat.mSampleRate,
                bufferSize: maxFrameCount
            )

            do {
                try capture.initialise(deviceID: deviceID)
                context.setDriverCapture(capture)
                driverCapture = capture
            } catch {
                logger.error("Failed to initialise driver capture: \(error)")
                return .failure(.captureStartFailed(error.localizedDescription))
            }
            undoStack.append { [self] in
                self.driverCapture?.stop()
                self.driverCapture = nil
            }
        }

        // Process tap mode: start the tap + aggregate device, which
        // owns input and output in a single clock domain. A failure
        // here fails the whole start — the route must never report
        // success while producing nothing.
        if captureMode == .processTap {
            let tap = ProcessTapCapture()
            let tapResult: Result<Void, ProcessTapError>
            if channelTapAssignments.isEmpty {
                tapResult = tap.start(outputDeviceID: configuredOutputDeviceID, context: context)
            } else {
                let channels = AudioChannel.allCases.filter { channel in
                    channelTapAssignments.contains { $0.bundleID == nil && $0.channel == channel }
                }
                let mixer = ChannelMixer(maxFrameCount: maxFrameCount, appAssignments: channelTapAssignments, channels: channels)
                tapResult = tap.startMixer(outputDeviceID: configuredOutputDeviceID, context: context,
                                           mixer: mixer, assignments: channelTapAssignments)
            }
            switch tapResult {
            case .success:
                processTapCapture = tap
            case .failure(let error):
                logger.error("Process tap failed to start: \(error.localizedDescription)")
                return .failure(.captureStartFailed(error.localizedDescription))
            }
            undoStack.append { [self] in
                self.processTapCapture?.stop()
                self.processTapCapture = nil
            }
        }

        isRunning = true
        undoStack.removeAll()
        logger.info("Render pipeline started successfully")
        return .success(())
    }

    /// Stops the render pipeline.
    /// - Returns: Success or an error describing the failure.
    func stop() -> Result<Void, HALIOError> {
        guard isRunning else {
            logger.info("Pipeline not running")
            return .success(())
        }

        logger.info("Stopping render pipeline...")

        var lastError: HALIOError?

        // Signal callbacks to output silence — prevents use-after-free
        // if HAL calls the callback between AudioOutputUnitStop and
        // callbackContext deallocation.
        callbackContext?.setIsStopping(true)

        // Stop process tap capture if active (its aggregate device
        // was the output; there is no output HAL unit to stop)
        processTapCapture?.stop()
        processTapCapture = nil

        // Stop the output HAL unit BEFORE unmapping shared memory so an
        // in-flight output callback can never read an unmapped ring buffer.
        if captureMode != .processTap, let outputManager = outputHALManager {
            if case .failure(let error) = outputManager.stop() {
                lastError = error
            }
            _ = outputManager.clearOutputRenderCallback()
            outputManager.uninitialise()
        }

        // Stop the input HAL unit (standard mode only)
        if let inputManager = inputHALManager {
            if case .failure(let error) = inputManager.stop() {
                lastError = error
            }
            _ = inputManager.clearInputCallback()
            inputManager.uninitialise()
        }

        // Log drift diagnostics before unmapping shared memory
        if let drift = driverCapture?.getDriftDiagnostics() {
            logger.info("Drift: start=\(drift.startGap) end=\(drift.endGap) delta=\(drift.deltaGap) overflows=\(drift.overflows)")
        }

        // Now safe to disconnect and unmap shared memory (no HAL callbacks in flight)
        driverCapture?.stop()
        driverCapture = nil

        // Log ring buffer diagnostics
        if let context = callbackContext {
            let diag = context.getDiagnostics()
            logger.info("Ring buffer: available=\(diag.availableToRead), underruns=\(diag.underruns), overflows=\(diag.overflows)")
        }

        // Release the callback context
        callbackContext = nil

        latestMeters = .silent

        isRunning = false
        logger.info("Render pipeline stopped")

        if let error = lastError {
            return .failure(error)
        }
        return .success(())
    }

    // MARK: - Gain Control

    /// Updates the input gain applied before EQ processing.
    func updateInputGain(linear: Float) {
        callbackContext?.setTargetInputGain(linear)
    }

    /// Updates the output gain applied after EQ processing.
    func updateOutputGain(linear: Float) {
        callbackContext?.setTargetOutputGain(linear)
    }

    /// Updates the boost gain applied before input gain.
    /// Used for volume boost (>100%) when output device can't go higher.
    /// Linear scale: 1.0 = unity (no boost), 2.0 = 2x boost (6dB gain).
    func updateBoostGain(linear: Float) {
        let context = callbackContext
        logger.debug("updateBoostGain: linear=\(linear), callbackContext=\(context != nil ? "exists" : "nil")")
        context?.setTargetBoostGain(linear)
    }

    /// Compensates the recording mix for the driver's read-side attenuation.
    func updateRecordingGain(linear: Float) {
        callbackContext?.recordingFeed.compensationGainBits.store(linear.bitPattern, ordering: .relaxed)
    }

    /// Updates the volume gain for shared memory capture mode.
    /// Ensures digital silence at 0% volume when reading from shared memory.
    /// Linear scale: 0.0 = silence, 1.0 = pass-through.
    func updateVolumeGain(linear: Float) {
        let context = callbackContext
        logger.debug("updateVolumeGain: linear=\(linear), callbackContext=\(context != nil ? "exists" : "nil")")
        context?.setTargetVolumeGain(linear)
    }

    // MARK: - EQ Control

    /// Sets the loudness-match gain applied on the flat-compare path.
    func setBypassMatchGain(linear: Float) {
        callbackContext?.setBypassMatchGain(linear: linear)
    }

    /// Drains loudness block energies from the render context's
    /// probes (display / pre-EQ / post-EQ). Control thread.
    /// Latest output spectrum bands (dBFS) for the stage display.
    func setSpectrumDemand(_ enabled: Bool) { callbackContext?.setSpectrumDemand(enabled) }

    func spectrumBands() -> [Float] {
        callbackContext?.spectrumAnalyzer.computeBands() ?? []
    }

    /// How many restages the context has seen; the loudness side
    /// watches this to reset its paired delta on configuration
    /// changes.
    var loudnessRestageCount: UInt64 {
        callbackContext?.restageCounter.load(ordering: .relaxed) ?? 0
    }

    /// Peak limiter gain reduction per channel (dB, >= 0) since the
    /// last call, for the Zone B limiter readout.
    func limiterGainReductionDB() -> [Float] {
        callbackContext?.limiterGainReductionDB() ?? [0, 0]
    }

    func drainLoudnessBlocks() -> (display: [Double], pre: [Double], post: [Double]) {
        guard let context = callbackContext else { return ([], [], []) }
        return (
            display: context.loudnessDisplayProbe.drainBlocks(),
            pre: context.loudnessInProbe.drainBlocks(),
            post: context.loudnessOutProbe.drainBlocks()
        )
    }

    /// Updates the processing mode on the audio thread.
    func updateProcessingMode(systemEQOff: Bool, compareMode: CompareMode) {
        let mode: Int32
        if systemEQOff {
            mode = 0
        } else if compareMode == .flat {
            mode = 2
        } else {
            mode = 1
        }
        callbackContext?.processingMode = mode
    }

    /// Updates whether meters are enabled on the audio thread.
    /// When disabled, visual meter calculations are skipped for performance.
    func setMetersEnabled(_ enabled: Bool) {
        callbackContext?.setMetersEnabled(enabled)
    }

    func setProcessingProofMeterDemand(_ enabled: Bool) {
        callbackContext?.setProcessingProofMeterDemand(enabled)
    }

    /// Fresh output energy for hearing dose; nil when no frames arrived since the last read.
    func consumeDoseRMSDB() -> Float? {
        callbackContext?.consumeDoseRMSDB()
    }

    /// Meters measure while on, even with the window hidden (tap deafness proof).
    func setMeterProbe(_ on: Bool) {
        callbackContext?.setMeterProbe(on)
    }

    /// Prepares the pipeline for a graceful stop by fading output to silence.
    /// Sets target gains to zero/unity so the audio thread's applyGain() ramps
    /// smoothly over the next callback cycle (~10ms at 48kHz). Call this
    /// ~50ms before stop() to allow the fade to complete.
    func prepareForStop() {
        guard isRunning else { return }
        callbackContext?.cancelSoftStart()
        callbackContext?.setTargetOutputGain(0)
        callbackContext?.setTargetInputGain(0)
        callbackContext?.setTargetBoostGain(1.0) // Unity — no boost on silence
    }

    // MARK: - EQ Coefficient Staging

    /// Stages coefficients for a single band (called from main thread).
    /// - Parameters:
    ///   - channel: Which channel(s) to update.
    ///   - layerIndex: Layer index (0 = user EQ).
    ///   - bandIndex: Band index within the layer.
    ///   - coefficients: New SVF coefficients.
    ///   - bypass: Whether this band is bypassed.
    func updateBandCoefficients(
        channel: EQChannelTarget,
        layerIndex: Int,
        bandIndex: Int,
        coefficients: SVFCoefficients,
        bypass: Bool
    ) {
        guard let context = callbackContext else { return }
        guard layerIndex >= 0 && layerIndex < EQLayerConstants.maxLayerCount else { return }

        switch channel {
        case .left:
            context.leftEQChains[layerIndex].stageBandUpdate(
                index: bandIndex,
                coefficients: coefficients,
                bypass: bypass
            )
        case .right:
            context.rightEQChains[layerIndex].stageBandUpdate(
                index: bandIndex,
                coefficients: coefficients,
                bypass: bypass
            )
        case .both:
            context.leftEQChains[layerIndex].stageBandUpdate(
                index: bandIndex, coefficients: coefficients, bypass: bypass)
            context.rightEQChains[layerIndex].stageBandUpdate(
                index: bandIndex, coefficients: coefficients, bypass: bypass)
        }
    }

    /// Keeps the render context's limiter linking in step with the
    /// channel mode; called on every full EQ restage.
    func setLimiterLinked(_ linked: Bool) {
        callbackContext?.setLimiterLinked(linked)
    }

    /// Stages full configuration (preset load, band count change).
    /// - Parameters:
    ///   - channel: Which channel(s) to update.
    ///   - layerIndex: Layer index (0 = user EQ).
    ///   - coefficients: All band coefficients.
    ///   - bypassFlags: Per-band bypass flags.
    ///   - activeBandCount: Number of active bands.
    ///   - layerBypass: Whether the entire layer is bypassed.
    func stageFullEQUpdate(
        channel: EQChannelTarget,
        layerIndex: Int,
        coefficients: [SVFCoefficients],
        bypassFlags: [Bool],
        activeBandCount: Int,
        layerBypass: Bool
    ) {
        guard let context = callbackContext else { return }
        guard layerIndex >= 0 && layerIndex < EQLayerConstants.maxLayerCount else { return }

        // Any restage changes the EQ the loudness delta describes.
        context.resetDeltaLoudness()

        switch channel {
        case .left:
            context.leftEQChains[layerIndex].stageFullUpdate(
                coefficients: coefficients,
                bypassFlags: bypassFlags,
                activeBandCount: activeBandCount,
                layerBypass: layerBypass
            )
        case .right:
            context.rightEQChains[layerIndex].stageFullUpdate(
                coefficients: coefficients,
                bypassFlags: bypassFlags,
                activeBandCount: activeBandCount,
                layerBypass: layerBypass
            )
        case .both:
            context.leftEQChains[layerIndex].stageFullUpdate(
                coefficients: coefficients,
                bypassFlags: bypassFlags,
                activeBandCount: activeBandCount,
                layerBypass: layerBypass
            )
            context.rightEQChains[layerIndex].stageFullUpdate(
                coefficients: coefficients,
                bypassFlags: bypassFlags,
                activeBandCount: activeBandCount,
                layerBypass: layerBypass
            )
        }
    }

    /// Stages layer bypass toggle.
    /// - Parameters:
    ///   - channel: Which channel(s) to update.
    ///   - layerIndex: Layer index (0 = user EQ).
    ///   - bypass: Whether to bypass the layer.
    func stageEQLayerBypass(
        channel: EQChannelTarget,
        layerIndex: Int,
        bypass: Bool
    ) {
        guard let context = callbackContext else { return }
        guard layerIndex >= 0 && layerIndex < EQLayerConstants.maxLayerCount else { return }

        switch channel {
        case .left:
            context.leftEQChains[layerIndex].stageLayerBypass(bypass)
        case .right:
            context.rightEQChains[layerIndex].stageLayerBypass(bypass)
        case .both:
            context.leftEQChains[layerIndex].stageLayerBypass(bypass)
            context.rightEQChains[layerIndex].stageLayerBypass(bypass)
        }
    }

    /// Returns the current sample rate (for coefficient recalculation).
    var sampleRate: Double {
        currentSampleRate
    }

    /// Returns the most recent meter snapshot from the audio thread.
    func currentMeters() -> LevelMeterSnapshot {
        guard let context = callbackContext else { return latestMeters }
        let snapshot = context.meterSnapshot()
        let rmsSnapshot = context.rmsSnapshot()
        let meters = LevelMeterSnapshot(
            inputDB: snapshot.input,
            outputDB: snapshot.output,
            inputRmsDB: rmsSnapshot.input,
            outputRmsDB: rmsSnapshot.output
        )
        latestMeters = meters
        return meters
    }

    // MARK: - Input Callback

    /// The input render callback. Called by the INPUT HAL unit when it has captured audio.
    /// This callback pulls audio from the input device and writes it to the ring buffers.
    private static let inputRenderCallback: AURenderCallback = { (
        inRefCon,
        ioActionFlags,
        inTimeStamp,
        inBusNumber,
        frameCount,
        ioData
    ) -> OSStatus in

        // Recover the callback context
        let context = Unmanaged<RenderCallbackContext>
            .fromOpaque(inRefCon)
            .takeUnretainedValue()

        // If pipeline is stopping, output silence and return early.
        // This prevents use-after-free if the HAL calls the callback
        // between AudioOutputUnitStop and callbackContext deallocation.
        if context.isStopping {
            if let ioData = ioData {
                RenderCallbackContext.zeroFill(ioData, frameCount: frameCount)
            }
            return noErr
        }

        guard let inputHALUnit = context.inputHALUnit else {
            // No input HAL unit - nothing to do
            return noErr
        }

        let safeFrames = min(frameCount, context.maxFrameCount)
        guard safeFrames > 0 else { return noErr }

        // Prepare the buffer list and pull audio from the input device
        let inputBufferList = context.prepareInputBufferList(frameCount: safeFrames)
        var flags = AudioUnitRenderActionFlags()

        let pullStatus = AudioUnitRender(
            inputHALUnit,
            &flags,
            inTimeStamp,
            HALIOManager.inputElementID,
            safeFrames,
            inputBufferList
        )

        if pullStatus != noErr {
            // Never call os_log on the real-time audio thread; increment atomic counter only
            inputCallCount &+= 1
            return noErr
        }

        // Apply boost gain before input gain (for volume > 100%)
        // Boost compensates for driver volume attenuation and should always be applied.
        // Load target gain atomically (relaxed ordering is sufficient for audio)
        let targetBoostGain = context.getTargetBoostGain()
        context.applyGain(
            to: context.inputSampleBuffers,
            frameCount: safeFrames,
            currentGain: &context.boostGainLinear,
            targetGain: targetBoostGain
        )

        // Apply input gain before writing to ring buffers (skip in full bypass mode)
        if context.processingMode != 0 {
            // Load target gain atomically (relaxed ordering is sufficient for audio)
            let targetInputGain = context.getTargetInputGain()
            context.applyGain(
                to: context.inputSampleBuffers,
                frameCount: safeFrames,
                currentGain: &context.inputGainLinear,
                targetGain: targetInputGain
            )
        }

        // Write captured audio to ring buffers
        context.writeToRingBuffers(frameCount: safeFrames)

        return noErr
    }

    // MARK: - Output Callback

    /// The output render callback. Called by the OUTPUT HAL unit when it needs audio data.
    /// This callback reads from ring buffers, processes through EQ, and provides output.
    private static let outputRenderCallback: AURenderCallback = { (
        inRefCon,
        ioActionFlags,
        inTimeStamp,
        inBusNumber,
        frameCount,
        ioData
    ) -> OSStatus in

        guard let ioData = ioData else {
            return noErr
        }

        // Recover the callback context
        let context = Unmanaged<RenderCallbackContext>
            .fromOpaque(inRefCon)
            .takeUnretainedValue()

        return renderOutput(context: context, output: ioData, frameCount: frameCount)
    }

    /// The actual HAL output callback body, also exercised without starting a device.
    nonisolated static func renderOutput(context: RenderCallbackContext,
                                         output ioData: UnsafeMutablePointer<AudioBufferList>,
                                         frameCount: UInt32) -> OSStatus {
        // If pipeline is stopping, output silence and return early.
        // This prevents use-after-free if the HAL calls the callback
        // between AudioOutputUnitStop and callbackContext deallocation.
        if context.isStopping {
            RenderCallbackContext.zeroFill(ioData, frameCount: frameCount)
            return noErr
        }

        // Do not call mach_thread_self / os_log inside the real-time render callback
        hasCheckedThreadPriority = true

        let mode = context.processingMode
        let safeFrames = min(frameCount, context.maxFrameCount)
        if safeFrames == 0 {
            RenderCallbackContext.zeroFill(ioData, frameCount: frameCount)
            return noErr
        }

        // 0. Provide frames for processing (handles both direct capture and ring buffer modes)
        let framesRead = context.provideFrames(frameCount: safeFrames)

        // If we got no samples, zero-fill output
        if framesRead == 0 {
            // DEBUG: To troubleshoot idle state, uncomment:
            // outputCallCount &+= 1
            // if outputCallCount % 1000 == 1 { audioThreadLogger.debug("Output #\(outputCallCount): No input audio (idle)") }
            RenderCallbackContext.zeroFill(ioData, frameCount: frameCount)
            context.updateOutputMeters(from: ioData, frameCount: safeFrames)
            return noErr
        }

        // 2. Process EQ on the output buffers in-place
        // Processing mode: 0 = full bypass, 1 = normal (EQ + gains), 2 = gains only (compare flat)
        if mode == 1 {
            context.measureLoudnessIn(frameCount: safeFrames)
            context.processEQ(frameCount: safeFrames)
        } else if mode == 2 {
            context.applyBypassMatchGain(frameCount: safeFrames)
        }
        // Apply output gain after EQ processing (skip in full bypass mode).
        // Normal processing has already applied it before the limiter.
        if mode != 0 {
            if mode != 1 {
                context.applyProcessingOutputGainWithSoftStart(frameCount: safeFrames)
            }
        }
        context.measureLoudnessOut(frameCount: safeFrames, normalProcessing: mode == 1)

        // 3. Copy processed audio to output buffer list
        let outputBuffers = context.outputBufferPointers
        let bufferCount = Int(ioData.pointee.mNumberBuffers)
        let framesToCopy = Int(safeFrames)
        let totalFrames = Int(frameCount)

        withUnsafeMutablePointer(to: &ioData.pointee.mBuffers) { buffersPtr in
            for index in 0..<bufferCount {
                if let destData = buffersPtr[index].mData?.assumingMemoryBound(to: Float.self) {
                    if index < outputBuffers.count {
                        memcpy(destData, outputBuffers[index], framesToCopy * MemoryLayout<Float>.size)
                        if totalFrames > framesToCopy {
                            memset(destData + framesToCopy, 0, (totalFrames - framesToCopy) * MemoryLayout<Float>.size)
                        }
                    } else {
                        memset(destData, 0, totalFrames * MemoryLayout<Float>.size)
                    }
                }
            }
        }

        // 5. Update output meters with rendered audio
        context.updateOutputMeters(from: ioData, frameCount: safeFrames)

        return noErr
    }

    // MARK: - Thread Priority Verification

    /// One-time check that the output callback thread has real-time priority.
    /// CoreAudio should set time-constraint policy on the HAL IO thread.
    /// This diagnostic verifies that assumption and logs a warning if not.
    /// Marked nonisolated because it runs on the audio thread.
    private nonisolated static func verifyThreadPriority() {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }

        var policy: policy_t = 0
        var info = thread_time_constraint_policy_data_t()
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<natural_t>.size)
        var mutableCount = count

        let result = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPtr in
                thread_policy_get(
                    thread,
                    thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY),
                    reboundPtr,
                    &mutableCount,
                    &policy
                )
            }
        }

        if result == KERN_SUCCESS && policy == THREAD_TIME_CONSTRAINT_POLICY {
            audioThreadLogger.info("Output callback has RT thread priority: period=\(info.period) computation=\(info.computation) constraint=\(info.constraint)")
        } else {
            audioThreadLogger.warning("Output callback thread does not have time-constraint (RT) policy (result=\(result), policy=\(policy))")
        }
    }
}
