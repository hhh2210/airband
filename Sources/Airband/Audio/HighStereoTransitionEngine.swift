import CoreAudio
import Foundation

/// The parts of `InputKeeper` that `AirbandController` drives, so tests can substitute a recorder.
protocol InputKeeperControlling: AnyObject, Sendable {
    var onDeviceDied: (@Sendable (AudioDeviceID) -> Void)? { get set }
    @discardableResult
    func startHolding(inputDeviceID: AudioDeviceID) -> Bool
    func stopHolding()
}

extension InputKeeper: InputKeeperControlling {}

/// Delays used to stay clear of the races in Apple's BTAudioHALPlugin.driver.
struct HighStereoTimingConfig: Sendable {
    /// After stopping InputKeeper, poll the input device's IsRunningSomewhere this often...
    var inputIdlePollInterval: TimeInterval = 0.020
    /// ...for at most this long. BTAudioHALPlugin ignores btfo=0 while the input shim's IO count is > 0.
    var inputIdleTimeout: TimeInterval = 0.300
    /// Extra settle after input IO stops, before btfo=0.
    var postInputIdleSettle: TimeInterval = 0.060
    /// After btfo=0, wait up to this long for 'avcp' to return to 'tacl' before any later btfo=1.
    var a2dpPollInterval: TimeInterval = 0.020
    var a2dpWaitTimeout: TimeInterval = 1.0
    /// After btfo=1, wait for 'avcp' == 'tsco' before starting InputKeeper (BTAudioHALPlugin reconfigures async).
    var scoPollInterval: TimeInterval = 0.025
    var scoWaitTimeout: TimeInterval = 1.5
    var postSCOSettle: TimeInterval = 0.060
    /// After output IO looks idle, wait this long before engaging (the engine re-checks right before btfo=1).
    var audioPauseRecheckDelay: TimeInterval = 0.120
    /// Extra device rescans after an engage, to pick up the sample rate once the link settles.
    var postEngageRefreshDelays: [TimeInterval] = [0.35, 1.05]
    /// While another device owns the AirPods ('hnet'), rescan this often: the route coming back
    /// doesn't reliably fire a property listener.
    var routedElsewhereRecheckInterval: TimeInterval = 2.0

    static let `default` = HighStereoTimingConfig()
}

enum HighStereoEngageOutcome: Equatable, Sendable {
    /// btfo=1 was accepted. `reachedSCO` is false if 'avcp' never reported 'tsco' within the timeout.
    case engaged(keeperHolding: Bool, reachedSCO: Bool, outputWasBusy: Bool)
    /// Output IO was running, so btfo=1 would land in 24 kHz Low Stereo. Nothing was sent.
    case outputBusy
    /// The device is already in 'tsco' (another app's mic session); BTAudioHALPlugin would ignore btfo=1.
    case waitingForA2DP
    /// Another device owns the AirPods ('hnet'); btfo=1 would be accepted but never reach 'tsco'. Nothing was sent.
    case routedElsewhere
    case failed(OSStatus)
    /// A newer engage/disengage request superseded this one.
    case cancelled
}

/// Runs every btfo / InputKeeper transition serially on one queue so a release (stop keeper,
/// wait for input IO to stop, btfo=0, wait for 'tacl') always finishes before the next btfo=1,
/// and is never aborted by a later request.
final class HighStereoTransitionEngine: @unchecked Sendable {
    let queue: DispatchQueue

    private let hardware: BluetoothAudioHardwareProviding
    private let keeper: InputKeeperControlling
    private let volume: StereoHFPVolumeController
    private let timing: HighStereoTimingConfig

    private let generationLock = NSLock()
    private var latestGeneration: UInt64 = 0

    /// Confined to `queue`: the device we sent btfo=1 to and haven't released yet.
    private var engagedOutputID: AudioDeviceID = 0

    init(
        hardware: BluetoothAudioHardwareProviding,
        keeper: InputKeeperControlling,
        volume: StereoHFPVolumeController,
        timing: HighStereoTimingConfig,
        queue: DispatchQueue
    ) {
        self.hardware = hardware
        self.keeper = keeper
        self.volume = volume
        self.timing = timing
        self.queue = queue
    }

    /// Record the newest request. In-flight engages with an older generation stop early;
    /// releases ignore generations and always run to completion.
    func noteRequest(generation: UInt64) {
        generationLock.withLock { latestGeneration = generation }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        generationLock.withLock { latestGeneration == generation }
    }

    func engage(
        outputID: AudioDeviceID,
        inputID: AudioDeviceID,
        holdInput: Bool,
        allowBusyOutput: Bool = false,
        generation: UInt64,
        completion: @escaping @Sendable (HighStereoEngageOutcome) -> Void
    ) {
        queue.async { [self] in
            completion(performEngage(
                outputID: outputID,
                inputID: inputID,
                holdInput: holdInput,
                allowBusyOutput: allowBusyOutput,
                generation: generation
            ))
        }
    }

    func release(
        outputID: AudioDeviceID,
        inputID: AudioDeviceID,
        reason: String,
        completion: @escaping @Sendable () -> Void
    ) {
        queue.async { [self] in
            performRelease(outputID: outputID, inputID: inputID, reason: reason, waitForA2DP: true)
            completion()
        }
    }

    /// Start InputKeeper on an already engaged device, only once it's in 'tsco'.
    func startKeeper(outputID: AudioDeviceID, inputID: AudioDeviceID, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard engagedOutputID == outputID, inputID != 0,
                  hardware.currentAudioProfile(outputID) == BluetoothAudioProfile.sco.rawValue
            else {
                completion(false)
                return
            }
            completion(keeper.startHolding(inputDeviceID: inputID))
        }
    }

    func stopKeeper(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            keeper.stopHolding()
            completion()
        }
    }

    /// The device vanished: drop our bookkeeping without touching btfo.
    func forget(outputID: AudioDeviceID) {
        queue.async { [self] in
            if engagedOutputID == outputID {
                engagedOutputID = 0
            }
            keeper.stopHolding()
            volume.reset()
        }
    }

    /// App termination: blocks the caller until the keeper is stopped and btfo=0 is sent.
    func shutdownSynchronously(inputID: AudioDeviceID) {
        queue.sync {
            let outputID = engagedOutputID
            guard outputID != 0 else {
                keeper.stopHolding()
                return
            }
            performRelease(outputID: outputID, inputID: inputID, reason: "app terminating", waitForA2DP: false)
        }
    }

    // MARK: - Queue-confined

    private func performEngage(
        outputID: AudioDeviceID,
        inputID: AudioDeviceID,
        holdInput: Bool,
        allowBusyOutput: Bool,
        generation: UInt64
    ) -> HighStereoEngageOutcome {
        guard isCurrent(generation) else { return .cancelled }
        guard hardware.isAlive(outputID) else { return .failed(kAudioHardwareBadDeviceError) }

        let profile = hardware.currentAudioProfile(outputID)
        if engagedOutputID == outputID && profile == BluetoothAudioProfile.sco.rawValue {
            let held = holdInput && inputID != 0 ? keeper.startHolding(inputDeviceID: inputID) : false
            return .engaged(keeperHolding: held, reachedSCO: true, outputWasBusy: false)
        }

        // BTAudioHALPlugin ignores btfo=1 while already in tsco ("HFPStereo HFP->HFP change format, ignore").
        if profile == BluetoothAudioProfile.sco.rawValue {
            // macOS only enters 48 kHz SCO when btfo=1 is already latched (for example after a
            // brief case-in/case-out reconnect where Airband forgot the device without sending btfo=0).
            if hardware.nominalSampleRate(outputID) >= 44_100.0 {
                EventLog.shared.log(
                    "Device \(outputID) is already in 48 kHz High Stereo SCO; adopting active session"
                )
                engagedOutputID = outputID
                let held = holdInput && inputID != 0 ? keeper.startHolding(inputDeviceID: inputID) : false
                return .engaged(keeperHolding: held, reachedSCO: true, outputWasBusy: false)
            }

            // A real external mic session (call, dictation) holds mono/low SCO: wait for it to finish.
            if inputID != 0 && hardware.isRunningSomewhere(inputID) {
                return .waitingForA2DP
            }

            // Idle low/mono SCO: either an orphaned btfo=1 after a disconnect blip, or an external
            // mic session that just stopped and is sitting on BTAudioHALPlugin's ~2s eSCO hang
            // timer (where currFormat is already 0, so a bare btfo=0 is ignored as a no-op).
            // Settle briefly so input IO finishes draining, then write btfo=1 -> btfo=0 so
            // currFormat flips 0 -> 1 -> 0 and BTAudioHALPlugin disconnects eSCO immediately.
            sleep(timing.postInputIdleSettle)
            guard isCurrent(generation) else { return .cancelled }
            guard hardware.isAlive(outputID) else { return .failed(kAudioHardwareBadDeviceError) }
            if inputID != 0 && hardware.isRunningSomewhere(inputID) {
                return .waitingForA2DP
            }
            if hardware.currentAudioProfile(outputID) == BluetoothAudioProfile.sco.rawValue {
                EventLog.shared.log(
                    "Device \(outputID) is in idle SCO (\(Int(hardware.nominalSampleRate(outputID))) Hz); cycling btfo 1 -> 0 to drop back to A2DP before re-engaging"
                )
                _ = hardware.setBluetoothFormat(outputID, format: BluetoothAudioProperty.formatStereoHFP)
                _ = hardware.setBluetoothFormat(outputID, format: BluetoothAudioProperty.formatA2DP)
                let returnedToA2DP = poll(interval: timing.a2dpPollInterval, timeout: timing.a2dpWaitTimeout) {
                    !self.isCurrent(generation)
                        || !self.hardware.isAlive(outputID)
                        || self.hardware.currentAudioProfile(outputID) == BluetoothAudioProfile.a2dp.rawValue
                }
                guard isCurrent(generation) else { return .cancelled }
                guard hardware.isAlive(outputID) else { return .failed(kAudioHardwareBadDeviceError) }
                guard returnedToA2DP, hardware.currentAudioProfile(outputID) == BluetoothAudioProfile.a2dp.rawValue else {
                    return .waitingForA2DP
                }
            }
        }

        // Another device owns the route: the write is accepted but 'avcp' stays 'hnet' until the
        // route comes back, which would leave us waiting on 'tsco' indefinitely. Read 'avcp' again
        // here: the idle-SCO handling above sleeps, and the route can move in the meantime.
        if hardware.currentAudioProfile(outputID) == BluetoothAudioProfile.routedElsewhere.rawValue {
            return .routedElsewhere
        }

        // BTUnifiedAudioDevice::SetFormat only sets mSCOFormatUpgradeStereo (48 kHz High Stereo)
        // when the virtual output device's IO count is 0. Otherwise SelectHFPCodec picks 24 kHz Low Stereo.
        let outputWasBusy = hardware.isRunningSomewhere(outputID)
        if outputWasBusy {
            guard allowBusyOutput else {
                EventLog.shared.log("Output IO is running on device \(outputID); holding off btfo=1 to avoid 24 kHz Low Stereo")
                return .outputBusy
            }
            EventLog.shared.log("Output IO is running on device \(outputID); sending btfo=1 anyway (falls back to waiting for a pause if it lands in 24 kHz)")
        }

        volume.prepareForEntry(outputDeviceID: outputID)
        guard isCurrent(generation) else {
            volume.reset()
            return .cancelled
        }

        let status = hardware.setBluetoothFormat(outputID, format: BluetoothAudioProperty.formatStereoHFP)
        guard status == noErr else {
            volume.reset()
            return .failed(status)
        }
        engagedOutputID = outputID

        // BTAudioHALPlugin finishes the SCO reconfigure asynchronously; starting IO on the input shim
        // before 'avcp' reports 'tsco' races it.
        let reachedSCO = poll(interval: timing.scoPollInterval, timeout: timing.scoWaitTimeout) {
            !self.isCurrent(generation)
                || self.hardware.currentAudioProfile(outputID) == BluetoothAudioProfile.sco.rawValue
        }
        guard isCurrent(generation) else { return .cancelled }

        guard reachedSCO else {
            EventLog.shared.log(
                "Device \(outputID) didn't report 'tsco' within \(Int(timing.scoWaitTimeout * 1000))ms of btfo=1; deferring InputKeeper"
            )
            return .engaged(keeperHolding: false, reachedSCO: false, outputWasBusy: outputWasBusy)
        }

        // Idle entry: put the saved A2DP volume back now instead of leaving bluetoothd's cached HFP level.
        volume.applySavedVolumeForIdleEntry(outputDeviceID: outputID)

        sleep(timing.postSCOSettle)
        guard isCurrent(generation) else { return .cancelled }

        let held = holdInput && inputID != 0 ? keeper.startHolding(inputDeviceID: inputID) : false
        return .engaged(keeperHolding: held, reachedSCO: true, outputWasBusy: outputWasBusy)
    }

    private func performRelease(outputID: AudioDeviceID, inputID: AudioDeviceID, reason: String, waitForA2DP: Bool) {
        let wasEngaged = engagedOutputID == outputID
        if wasEngaged {
            engagedOutputID = 0
        }
        let alive = hardware.isAlive(outputID)

        let plan = wasEngaged && alive ? volume.fadeOutForRelease(outputDeviceID: outputID) : nil

        keeper.stopHolding()

        guard wasEngaged, alive else {
            if let plan {
                volume.completeRelease(outputDeviceID: outputID, plan: plan)
            }
            return
        }

        // BTAudioHALPlugin drops btfo=0 ("HFPStereo Transit out of HFP profile ignored") while the
        // input shim still has IO running, so wait for our IOProc to actually stop.
        if inputID != 0 {
            let idle = poll(interval: timing.inputIdlePollInterval, timeout: timing.inputIdleTimeout) {
                !self.hardware.isRunningSomewhere(inputID)
            }
            if !idle {
                EventLog.shared.log(
                    "Input device \(inputID) still running \(Int(timing.inputIdleTimeout * 1000))ms after releasing InputKeeper (another app using the mic?); btfo=0 may be ignored"
                )
            }
            sleep(timing.postInputIdleSettle)
        }

        EventLog.shared.log("Releasing High Stereo on device \(outputID) (\(public: reason))")
        hardware.setBluetoothFormat(outputID, format: BluetoothAudioProperty.formatA2DP)

        if waitForA2DP {
            let backInA2DP = poll(interval: timing.a2dpPollInterval, timeout: timing.a2dpWaitTimeout) {
                guard self.hardware.isAlive(outputID) else { return true }
                let profile = self.hardware.currentAudioProfile(outputID)
                // 'hnet' won't turn into 'tacl' until another device gives the route back.
                return profile == BluetoothAudioProfile.a2dp.rawValue
                    || profile == BluetoothAudioProfile.routedElsewhere.rawValue
            }
            if !backInA2DP {
                EventLog.shared.log(
                    "Device \(outputID) still not in 'tacl' \(Int(timing.a2dpWaitTimeout * 1000))ms after btfo=0"
                )
            }
        }

        if let plan {
            volume.completeRelease(outputDeviceID: outputID, plan: plan)
        }
    }

    private func poll(interval: TimeInterval, timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = DispatchTime.now() + timeout
        while true {
            if condition() { return true }
            if DispatchTime.now() >= deadline { return false }
            sleep(interval)
        }
    }

    private func sleep(_ seconds: TimeInterval) {
        if seconds > 0 {
            Thread.sleep(forTimeInterval: seconds)
        }
    }
}
