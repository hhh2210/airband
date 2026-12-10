import AVFoundation
import CoreAudio
import XCTest
@testable import Airband

/// A fake AirPods pair that reproduces the BTAudioHALPlugin behaviors Airband has to work around:
/// - btfo=1 while output IO is running lands in 24 kHz Low Stereo instead of 48 kHz High Stereo.
/// - btfo=0 is ignored while the input shim still has IO running.
/// - btfo=1 is ignored while already in 'tsco'.
/// - 'avcp' changes asynchronously after btfo writes.
/// - While another device owns the route ('hnet'), btfo writes are accepted but only take effect
///   once the route comes back, and the return doesn't necessarily fire a listener.
/// It also records any hardware call made on the main thread.
final class ScriptedHeadsetHardware: BluetoothAudioHardwareProviding, @unchecked Sendable {
    static let outputID: AudioDeviceID = 200
    static let inputID: AudioDeviceID = 201
    /// A second supported headset, present only after `connectOtherHeadset(profile:)`.
    static let otherOutputID: AudioDeviceID = 300

    private let lock = NSLock()
    private let linkQueue = DispatchQueue(label: "test.scriptedHeadset.link")

    private var profile: BluetoothAudioProfile = .a2dp
    private var btfoFormat: UInt32 = BluetoothAudioProperty.formatA2DP
    /// The profile and rate the route comes back in after another device lets go of it.
    private var returnProfile: BluetoothAudioProfile = .a2dp
    private var returnSampleRate: Double = 48_000
    /// Bumped for every btfo write that changes the link, so a delayed reconfigure that a later
    /// write superseded doesn't land on top of it.
    private var linkChangeToken = 0
    private var profileReadable = true
    private var otherHeadsetProfile: BluetoothAudioProfile?
    private var sampleRate: Double = 48_000
    private var outputRunning = false
    private var inputRunning = false
    private var events: [String] = []
    private var listeners: [@Sendable () -> Void] = []
    private var mainThreadCalls: [String] = []
    private var discoveryCount = 0
    private var allowed: Bool? = true
    private var shen = true
    private var inputPresent = true

    var name = "Test AirPods Pro"
    var modelUID: String?
    var isConnected = true
    var isStereoHFPSupported = true
    var scoDelay: TimeInterval = 0.05
    var a2dpDelay: TimeInterval = 0.05
    var inputStopDelay: TimeInterval = 0.04
    var discoveryDelay: TimeInterval = 0
    /// Number of upcoming btfo=1 writes that land in 24 kHz regardless of output IO.
    var forcedLowStereoEngages = 0
    var busyEngageLandsHighStereo = false
    var outputStartsAtNextIOCheck = false
    /// Whether btfo writes made while 'hnet' take effect when the route comes back. What
    /// BTAudioHALPlugin really does here is unverified, so tests run both ways.
    var latchesFormatWhileRoutedElsewhere = true
    /// Values returned, in order, by the next `currentAudioProfile` reads of the output device
    /// (engine reads only; discovery builds its snapshot directly). Then live state again.
    var scriptedProfileReads: [UInt32?] = []

    // MARK: Test controls and inspection

    var recordedEvents: [String] { lock.withLock { events } }
    var btfoWrites: [UInt32] {
        recordedEvents.compactMap { $0 == "btfo=1" ? 1 : ($0 == "btfo=0" ? 0 : nil) }
    }
    var currentSampleRate: Double { lock.withLock { sampleRate } }
    var callsOnMainThread: [String] { lock.withLock { mainThreadCalls } }
    var discoveries: Int { lock.withLock { discoveryCount } }

    func record(_ event: String) {
        lock.withLock { events.append(event) }
    }

    var profileName: String {
        lock.withLock { BluetoothAudioProfile.fourCCString(profile.rawValue) }
    }

    func setOutputRunning(_ running: Bool) {
        lock.withLock { outputRunning = running }
        fireListeners()
    }

    /// `'shal'`: false while a Bluetooth keyboard/mouse blocks Stereo HFP. Fires listeners like BTAudioHALPlugin.
    func setStereoHFPAllowed(_ value: Bool?) {
        lock.withLock { allowed = value }
        fireListeners()
    }

    /// `'shen'` only mirrors whether the current HFP codec is stereo: AirPods Pro read 0 in A2DP, AirPods Max 2 read 1.
    func setStereoHFPEnabledFlag(_ value: Bool) {
        lock.withLock { shen = value }
    }

    func setInputRunning(_ running: Bool) {
        lock.withLock { inputRunning = running }
    }

    func setConnected(_ connected: Bool) {
        lock.withLock { isConnected = connected }
        fireListeners()
    }

    func setProfile(_ newProfile: BluetoothAudioProfile, sampleRate newRate: Double) {
        lock.withLock {
            profile = newProfile
            sampleRate = newRate
        }
        fireListeners()
    }

    func setInputPresent(_ present: Bool) {
        lock.withLock { inputPresent = present }
        fireListeners()
    }

    func dropToLowStereo() {
        lock.withLock { sampleRate = 24_000 }
        fireListeners()
    }

    /// Another device (an iPhone) takes or gives back the AirPods' audio route. The Mac keeps a
    /// visible device whose 'avcp' reads 'hnet'; pass `notify: false` for a return that fires no listener.
    func setRoutedElsewhere(_ elsewhere: Bool, notify: Bool = true) {
        lock.withLock {
            if elsewhere {
                if profile != .routedElsewhere {
                    returnProfile = profile == .sco ? .sco : .a2dp
                    returnSampleRate = sampleRate
                }
                profile = .routedElsewhere
                events.append("avcp=hnet")
            } else if profile == .routedElsewhere {
                profile = returnProfile
                sampleRate = returnSampleRate
                events.append("avcp=\(BluetoothAudioProfile.fourCCString(profile.rawValue))")
            }
        }
        if notify { fireListeners() }
    }

    /// `'avcp'` can't be read (returns nil) while false.
    func setProfileReadable(_ readable: Bool, notify: Bool = true) {
        lock.withLock { profileReadable = readable }
        if notify { fireListeners() }
    }

    /// Adds a second supported headset to discovery, in the given profile.
    func connectOtherHeadset(profile otherProfile: BluetoothAudioProfile) {
        lock.withLock { otherHeadsetProfile = otherProfile }
        fireListeners()
    }

    /// IO stops asynchronously after AudioDeviceStop, like the real input shim's IO count.
    func stopInputSoon() {
        linkQueue.asyncAfter(deadline: .now() + inputStopDelay) { [self] in
            setInputRunning(false)
            fireListeners()
        }
    }

    func fireListeners() {
        let blocks = lock.withLock { listeners }
        for block in blocks { block() }
    }

    private func touch(_ name: String) {
        if Thread.isMainThread {
            lock.withLock { mainThreadCalls.append(name) }
        }
    }

    // MARK: BluetoothAudioHardwareProviding

    func allDevices() -> [AudioDeviceID] { touch("allDevices"); return [Self.outputID, Self.inputID] }
    func defaultOutputDeviceID() -> AudioDeviceID { touch("defaultOutputDeviceID"); return Self.outputID }
    func defaultInputDeviceID() -> AudioDeviceID { touch("defaultInputDeviceID"); return Self.inputID }
    func isAlive(_ deviceID: AudioDeviceID) -> Bool { touch("isAlive"); return true }

    func isRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        touch("isRunningSomewhere")
        let started: Bool = lock.withLock {
            guard deviceID == Self.outputID, outputStartsAtNextIOCheck else { return false }
            outputStartsAtNextIOCheck = false
            outputRunning = true
            return true
        }
        if started { fireListeners() }
        return lock.withLock {
            switch deviceID {
            case Self.outputID: return outputRunning
            case Self.inputID: return inputRunning
            default: return false
            }
        }
    }

    func transportType(_ deviceID: AudioDeviceID) -> UInt32? { touch("transportType"); return kAudioDeviceTransportTypeBluetooth }
    func deviceName(_ deviceID: AudioDeviceID) -> String? { touch("deviceName"); return name }
    func deviceModelUID(_ deviceID: AudioDeviceID) -> String? { touch("deviceModelUID"); return modelUID }
    func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        touch("deviceUID")
        return deviceID == Self.outputID ? "TEST:output" : "TEST:input"
    }
    func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        touch("nominalSampleRate")
        return deviceID == Self.otherOutputID ? 48_000 : currentSampleRate
    }
    func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int { touch("streamCount"); return 1 }
    func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] { touch("relatedDevices"); return [Self.inputID] }
    func stereoHFPSupported(_ deviceID: AudioDeviceID) -> Bool { touch("stereoHFPSupported"); return true }
    func stereoHFPAllowed(_ deviceID: AudioDeviceID) -> Bool? { touch("stereoHFPAllowed"); return lock.withLock { allowed } }
    func stereoHFPEnabled(_ deviceID: AudioDeviceID) -> Bool { touch("stereoHFPEnabled"); return lock.withLock { shen } }
    func isFormatSettable(_ deviceID: AudioDeviceID) -> Bool { touch("isFormatSettable"); return true }

    func currentAudioProfile(_ deviceID: AudioDeviceID) -> UInt32? {
        touch("currentAudioProfile")
        return lock.withLock {
            if deviceID == Self.otherOutputID { return otherHeadsetProfile?.rawValue }
            if deviceID == Self.outputID, !scriptedProfileReads.isEmpty {
                return scriptedProfileReads.removeFirst()
            }
            return profileReadable ? profile.rawValue : nil
        }
    }

    @discardableResult
    func setBluetoothFormat(_ deviceID: AudioDeviceID, format: UInt32) -> OSStatus {
        touch("setBluetoothFormat")
        if deviceID == Self.otherOutputID {
            record("btfo@other=\(format)")
            return noErr
        }
        record("btfo=\(format)")
        let routedElsewhere: Bool = lock.withLock {
            guard profile == .routedElsewhere else { return false }
            // Accepted, but 'avcp' stays 'hnet' until the route comes back.
            guard latchesFormatWhileRoutedElsewhere else {
                events.append("btfo=\(format) not latched (hnet)")
                return true
            }
            if btfoFormat == format { return true }
            btfoFormat = format
            if format == BluetoothAudioProperty.formatA2DP && inputRunning {
                events.append("btfo=0 ignored (input IO running)")
                return true
            }
            linkChangeToken += 1
            if format == BluetoothAudioProperty.formatStereoHFP {
                returnProfile = .sco
                returnSampleRate = (outputRunning && !busyEngageLandsHighStereo) ? 24_000 : 48_000
            } else {
                returnProfile = .a2dp
                returnSampleRate = 48_000
            }
            return true
        }
        if routedElsewhere {
            return noErr
        }
        if format == BluetoothAudioProperty.formatStereoHFP {
            let (sameFormat, alreadySCO, lowStereo, token): (Bool, Bool, Bool, Int) = lock.withLock {
                if btfoFormat == format { return (true, false, false, linkChangeToken) }
                btfoFormat = format
                if profile == .sco { return (false, true, false, linkChangeToken) }
                let forced = forcedLowStereoEngages > 0
                if forced { forcedLowStereoEngages -= 1 }
                linkChangeToken += 1
                return (false, false, (outputRunning && !busyEngageLandsHighStereo) || forced, linkChangeToken)
            }
            if sameFormat {
                return noErr
            }
            if alreadySCO {
                record("btfo=1 ignored (already tsco)")
                return noErr
            }
            linkQueue.asyncAfter(deadline: .now() + scoDelay) { [self] in
                lock.withLock {
                    // A later btfo write superseded this reconfigure.
                    guard linkChangeToken == token else { return }
                    // Another device took the route before the reconfigure finished.
                    if profile == .routedElsewhere {
                        returnProfile = .sco
                        returnSampleRate = lowStereo ? 24_000 : 48_000
                        return
                    }
                    profile = .sco
                    sampleRate = lowStereo ? 24_000 : 48_000
                    events.append("avcp=tsco")
                }
                fireListeners()
            }
        } else {
            let (sameFormat, inputBusy, token): (Bool, Bool, Int) = lock.withLock {
                if btfoFormat == format { return (true, false, linkChangeToken) }
                btfoFormat = format
                if inputRunning { return (false, true, linkChangeToken) }
                linkChangeToken += 1
                return (false, false, linkChangeToken)
            }
            if sameFormat {
                record("btfo=0 ignored (currFormat already 0)")
                return noErr
            }
            if inputBusy {
                record("btfo=0 ignored (input IO running)")
                return noErr
            }
            linkQueue.asyncAfter(deadline: .now() + a2dpDelay) { [self] in
                lock.withLock {
                    guard linkChangeToken == token else { return }
                    if profile == .routedElsewhere {
                        returnProfile = .a2dp
                        returnSampleRate = 48_000
                        return
                    }
                    profile = .a2dp
                    sampleRate = 48_000
                    events.append("avcp=tacl")
                }
                fireListeners()
            }
        }
        return noErr
    }

    func getVirtualMainVolume(_ deviceID: AudioDeviceID) -> Float? { touch("getVirtualMainVolume"); return 0.5 }
    func hasSettableVirtualMainVolume(_ deviceID: AudioDeviceID) -> Bool { touch("hasSettableVirtualMainVolume"); return true }
    func hasSettableVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool { touch("hasSettableVolume"); return true }
    func getChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? { touch("getChannelVolume"); return 0.5 }
    func setChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, volume: Float) -> OSStatus {
        touch("setChannelVolume")
        return noErr
    }
    func setVirtualMainVolume(_ deviceID: AudioDeviceID, volume: Float) -> OSStatus { touch("setVirtualMainVolume"); return noErr }

    func addPropertyListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? {
        touch("addPropertyListener")
        lock.withLock { listeners.append(block) }
        return nil
    }

    func discoverBluetoothHeadsets() -> [BluetoothHeadsetDevice] {
        touch("discoverBluetoothHeadsets")
        if discoveryDelay > 0 {
            Thread.sleep(forTimeInterval: discoveryDelay)
        }
        return lock.withLock {
            discoveryCount += 1
            guard isConnected else { return [] }
            var found = [BluetoothHeadsetDevice(
                outputDeviceID: Self.outputID,
                inputDeviceID: inputPresent ? Self.inputID : nil,
                name: name,
                outputUID: "TEST:output",
                modelUID: modelUID,
                transportType: kAudioDeviceTransportTypeBluetooth,
                stereoHFPSupported: isStereoHFPSupported,
                stereoHFPAllowed: allowed,
                stereoHFPEnabled: shen,
                formatSettable: isStereoHFPSupported,
                currentProfileRaw: profileReadable ? profile.rawValue : nil,
                nominalSampleRate: sampleRate,
                isOutputRunning: outputRunning,
                isInputRunning: inputRunning,
                isDefaultOutput: true
            )]
            if let otherHeadsetProfile {
                found.append(BluetoothHeadsetDevice(
                    outputDeviceID: Self.otherOutputID,
                    inputDeviceID: nil,
                    name: "Other AirPods",
                    outputUID: "TEST:other",
                    modelUID: modelUID,
                    transportType: kAudioDeviceTransportTypeBluetooth,
                    stereoHFPSupported: true,
                    stereoHFPAllowed: true,
                    stereoHFPEnabled: true,
                    formatSettable: true,
                    currentProfileRaw: otherHeadsetProfile.rawValue,
                    nominalSampleRate: 48_000,
                    isOutputRunning: false,
                    isInputRunning: false,
                    isDefaultOutput: false
                ))
            }
            return found
        }
    }
}

final class RecordingInputKeeper: InputKeeperControlling, @unchecked Sendable {
    private let hardware: ScriptedHeadsetHardware
    private let lock = NSLock()
    private var holding = false
    private var starts = 0

    var onDeviceDied: (@Sendable (AudioDeviceID) -> Void)?
    var startDelay: TimeInterval = 0

    init(hardware: ScriptedHeadsetHardware) {
        self.hardware = hardware
    }

    var isHolding: Bool { lock.withLock { holding } }
    var startCalls: Int { lock.withLock { starts } }

    func startHolding(inputDeviceID: AudioDeviceID) -> Bool {
        lock.withLock { starts += 1 }
        if startDelay > 0 { Thread.sleep(forTimeInterval: startDelay) }
        if lock.withLock({ holding }) { return true }
        hardware.record("keeper.start(avcp=\(hardware.profileName))")
        hardware.setInputRunning(true)
        lock.withLock { holding = true }
        return true
    }

    func stopHolding() {
        let wasHolding = lock.withLock {
            let was = holding
            holding = false
            return was
        }
        guard wasHolding else { return }
        hardware.record("keeper.stop")
        hardware.stopInputSoon()
    }
}

@MainActor
final class HighStereoTransitionTests: XCTestCase {
    private var hardware: ScriptedHeadsetHardware!
    private var keeper: RecordingInputKeeper!

    override func setUp() {
        super.setUp()
        hardware = ScriptedHeadsetHardware()
        keeper = RecordingInputKeeper(hardware: hardware)
    }

    private static var fastVolumeConfig: StereoHFPTransitionConfig {
        var config = StereoHFPTransitionConfig.default
        config.fadeOutDuration = 0.01
        config.fadeOutSteps = 2
        config.fadeOutMaxDuration = 0.02
        config.postFadeOutSettle = 0
        config.entryFadeInDuration = 0.01
        config.entryFadeInSteps = 2
        config.entrySettleDelay = 0.05
        config.volumeSyncInterval = 0.01
        config.volumeSyncTimeout = 0.1
        config.rebalanceCheckDelays = []
        return config
    }

    private static var timing: HighStereoTimingConfig {
        var timing = HighStereoTimingConfig.default
        timing.audioPauseRecheckDelay = 0.03
        timing.postEngageRefreshDelays = []
        timing.routedElsewhereRecheckInterval = 0.05
        return timing
    }

    private func makeController() -> AirbandController {
        let suite = "AirbandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            defaults: defaults,
            timing: Self.timing,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false
        )
        waitUntil("first device scan") { controller.selectedHeadset != nil }
        return controller
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func index(of event: String, in events: [String], after start: Int = 0) -> Int? {
        events.indices.dropFirst(start).first { events[$0] == event }
    }

    func testEngagingWhileAudioPlaysFallsBackToWaitingForPauseWhenBusyEngageLandsLow() {
        hardware.setOutputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("busy engage lands low, releases and waits for a pause") {
            controller.state == .pendingAudioPause && self.hardware.btfoWrites == [1, 0]
        }
        XCTAssertEqual(controller.state.badgeText, L10n.text("Pause audio for 48 kHz"))

        hardware.fireListeners()
        spin(0.3)
        XCTAssertEqual(controller.state, .pendingAudioPause)
        XCTAssertEqual(hardware.btfoWrites, [1, 0])

        hardware.setOutputRunning(false)
        waitUntil("auto-engages once playback pauses") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testEngagingWhileAudioPlaysEngages48kImmediatelyWhenHardwareAllowsIt() {
        hardware.busyEngageLandsHighStereo = true
        hardware.setOutputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("engages while audio keeps playing") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)

        hardware.fireListeners()
        spin(0.3)
        XCTAssertEqual(controller.state, .activeHighStereo)
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testAirPodsMax2FallsBackToWaitingForOutputIdleThenEngages48k() {
        hardware.name = "don’s AirPods Max 2"
        hardware.modelUID = "202d 4c"
        hardware.setStereoHFPEnabledFlag(true)
        hardware.setOutputRunning(true)
        let controller = makeController()
        XCTAssertEqual(controller.selectedHeadset?.isAirPodsMax, true)
        XCTAssertEqual(controller.selectedHeadset?.canUseStereoHFP, true)

        controller.isEnabled = true
        waitUntil("busy engage lands low and waits for output idle") {
            controller.state == .pendingAudioPause && self.hardware.btfoWrites == [1, 0]
        }

        hardware.setOutputRunning(false)
        waitUntil("engages once output IO stops") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testBusyEngageRaceStartingPlaybackBeforeHardwareQueueFallsBackToWaitingForPause() {
        let controller = makeController()
        hardware.outputStartsAtNextIOCheck = true

        controller.isEnabled = true
        waitUntil("lands low, releases and waits for a pause") {
            controller.state == .pendingAudioPause && self.hardware.btfoWrites == [1, 0]
        }

        controller.isEnabled = false
        waitUntil("off") { controller.state == .off }
        controller.isEnabled = true
        XCTAssertEqual(controller.state, .pendingAudioPause)
        spin(0.3)
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
    }

    func testBusyEngageFailurePersistsAcrossManualToggles() {
        hardware.setOutputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("busy engage lands low and falls back") {
            controller.state == .pendingAudioPause && self.hardware.btfoWrites == [1, 0]
        }

        for _ in 0..<2 {
            controller.isEnabled = false
            waitUntil("off") { controller.state == .off }
            controller.isEnabled = true
            XCTAssertEqual(controller.state, .pendingAudioPause)
            spin(0.2)
        }
        XCTAssertEqual(hardware.btfoWrites, [1, 0])

        hardware.setOutputRunning(false)
        waitUntil("engages once playback pauses") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
    }

    func testSuccessfulBusyEngageClearsBusyFlagSoLaterLowStereoDoesNotDisableBusyEngage() {
        hardware.busyEngageLandsHighStereo = true
        hardware.setOutputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("engages 48 kHz while audio plays") { controller.state == .activeHighStereo }

        hardware.dropToLowStereo()
        waitUntil("reports the 24 kHz drop") { controller.state == .activeLowOrDegraded(sampleRate: 24_000) }
        spin(0.2)
        XCTAssertEqual(hardware.btfoWrites, [1])

        controller.isEnabled = false
        waitUntil("off") { controller.state == .off }
        controller.isEnabled = true
        waitUntil("busy engage still allowed") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
    }

    func testDiscoveryBurstWhenInputAppearsLateStartsKeeperOnceWithoutExhaustingRetries() {
        keeper.startDelay = 0.3
        hardware.setInputPresent(false)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("reports High Stereo") { controller.state == .activeHighStereo }

        hardware.setInputPresent(true)
        for _ in 0..<10 {
            hardware.fireListeners()
            spin(0.02)
        }
        waitUntil("keeper holding") { controller.isKeeperHolding }
        spin(0.2)
        XCTAssertEqual(keeper.startCalls, 1)
        XCTAssertTrue(controller.isKeeperHolding)
    }

    func testLateInputDeviceUpdatesActiveInputIDEvenWhenPrewarmMicIsOff() {
        hardware.inputStopDelay = 0.1
        hardware.setInputPresent(false)
        let controller = makeController()
        controller.prewarmMic = false

        controller.isEnabled = true
        waitUntil("reports High Stereo") { controller.state == .activeHighStereo }

        let scans = hardware.discoveries
        hardware.setInputPresent(true)
        waitUntil("input device discovered") {
            self.hardware.discoveries > scans && controller.selectedHeadset?.inputDeviceID != nil
        }

        hardware.setInputRunning(true)
        hardware.stopInputSoon()
        controller.isEnabled = false
        waitUntil("released") { controller.state == .off && self.hardware.profileName == "tacl" }
        let events = hardware.recordedEvents
        XCTAssertFalse(events.contains { $0.contains("ignored") }, "\(events)")
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
    }

    func testEngineRechecksOutputIOOnHardwareQueueBeforeBtfo() {
        let volume = StereoHFPVolumeController(hardware: hardware, config: Self.fastVolumeConfig)
        let engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: keeper,
            volume: volume,
            timing: Self.timing,
            queue: DispatchQueue(label: "test.engine")
        )
        // Playback started after the main actor's snapshot said idle.
        hardware.setOutputRunning(true)
        engine.noteRequest(generation: 1)

        let done = expectation(description: "engage outcome")
        engine.engage(
            outputID: ScriptedHeadsetHardware.outputID,
            inputID: ScriptedHeadsetHardware.inputID,
            holdInput: true,
            generation: 1
        ) { outcome in
            XCTAssertEqual(outcome, .outputBusy)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(hardware.btfoWrites, [])
        XCTAssertFalse(keeper.isHolding)
    }

    // (b) A quick OFF -> ON must still run stopHolding + btfo=0, and wait for 'tacl' before btfo=1.
    func testRapidOffOnCompletesReleaseAndWaitsForA2DPBeforeReengaging() {
        hardware.a2dpDelay = 0.15
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("first engage") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        controller.isEnabled = false
        XCTAssertEqual(controller.state, .disabling)
        controller.isEnabled = true

        waitUntil("re-engaged at 48 kHz", timeout: 5) {
            controller.state == .activeHighStereo && controller.isKeeperHolding && self.hardware.btfoWrites == [1, 0, 1]
        }

        let events = hardware.recordedEvents
        XCTAssertFalse(events.contains { $0.contains("ignored") }, "BTAudioHALPlugin would have ignored a write: \(events)")
        guard let firstStart = index(of: "keeper.start(avcp=tsco)", in: events),
              let stop = index(of: "keeper.stop", in: events, after: firstStart),
              let release = index(of: "btfo=0", in: events, after: stop),
              let backToA2DP = index(of: "avcp=tacl", in: events, after: release),
              let reengage = index(of: "btfo=1", in: events, after: backToA2DP),
              let secondStart = index(of: "keeper.start(avcp=tsco)", in: events, after: reengage)
        else {
            return XCTFail("Unexpected transition order: \(events)")
        }
        XCTAssertLessThan(stop, release)
        XCTAssertLessThan(backToA2DP, reengage)
        XCTAssertLessThan(reengage, secondStart)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    // Turning off shows "Turning Off…" (and the menu spinner) until btfo=0 has landed in 'tacl'.
    func testDisableShowsDisablingUntilReleaseFinishes() {
        hardware.a2dpDelay = 0.2
        let controller = makeController()

        controller.isEnabled = true
        XCTAssertEqual(controller.state, .enabling)
        XCTAssertTrue(controller.state.isTransitioning)
        waitUntil("engaged") { controller.state == .activeHighStereo }
        XCTAssertFalse(controller.state.isTransitioning)

        controller.isEnabled = false
        XCTAssertEqual(controller.state, .disabling)
        XCTAssertEqual(controller.state.badgeText, L10n.text("Turning Off…"))
        XCTAssertTrue(controller.state.isTransitioning)
        XCTAssertFalse(controller.state.isActivelyEngaged)

        waitUntil("release finished") { controller.state == .off }
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
        XCTAssertEqual(hardware.profileName, "tacl")
        XCTAssertFalse(controller.state.isTransitioning)
    }

    // (c) InputKeeper must not race BTAudioHALPlugin's async SCO reconfigure.
    func testInputKeeperStartsOnlyAfterProfileReachesSCO() {
        hardware.scoDelay = 0.25
        let controller = makeController()

        controller.isEnabled = true
        XCTAssertEqual(controller.state, .enabling)
        waitUntil("keeper holding") { controller.isKeeperHolding }

        let events = hardware.recordedEvents
        guard let btfo = index(of: "btfo=1", in: events),
              let sco = index(of: "avcp=tsco", in: events),
              let start = events.firstIndex(where: { $0.hasPrefix("keeper.start") })
        else {
            return XCTFail("Unexpected transition order: \(events)")
        }
        XCTAssertLessThan(btfo, sco)
        XCTAssertLessThan(sco, start)
        XCTAssertEqual(events[start], "keeper.start(avcp=tsco)")
        waitUntil("reports High Stereo") { controller.state == .activeHighStereo }
    }

    func testInstantMicStartsWhenInputDeviceAppearsAfterEngage() {
        hardware.setInputPresent(false)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("reports High Stereo") { controller.state == .activeHighStereo }
        spin(0.1)
        XCTAssertFalse(controller.isKeeperHolding)
        XCTAssertFalse(hardware.recordedEvents.contains { $0.hasPrefix("keeper.start") })

        hardware.setInputPresent(true)
        waitUntil("keeper holding") { controller.isKeeperHolding }
        XCTAssertTrue(hardware.recordedEvents.contains("keeper.start(avcp=tsco)"))
        XCTAssertEqual(hardware.btfoWrites, [1])
    }

    // AirPods come back to this Mac while an iPhone still owns their route, so 'avcp' reads 'hnet'.
    // btfo=1 is accepted but never reaches 'tsco', and the route coming back may fire no listener.
    func testDoesNotStickOnSwitchingWhileAnotherDeviceOwnsTheAirPods() {
        hardware.setRoutedElsewhere(true)
        let controller = makeController()

        controller.isEnabled = true
        spin(2.0)
        XCTAssertNotEqual(controller.state, .enabling, "stuck on \"Switching…\" while another device owns the AirPods")

        hardware.setRoutedElsewhere(false, notify: false)
        waitUntil("engaged once the AirPods are back") {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
    }

    // AirPods reconnect while an iPhone owns them: 'avcp' reads 'hnet', and btfo=1 would be accepted
    // without ever reaching 'tsco', which used to leave the menu on "Switching…" until some unrelated
    // property change happened to trigger a rescan.
    func testWaitsWhileAnotherDeviceOwnsTheAirPodsThenEngagesWhenTheyComeBack() {
        hardware.setRoutedElsewhere(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("waiting for the other device") { controller.state == .waitingForOtherDevice }
        XCTAssertEqual(controller.state.badgeText, L10n.text("In Use on Another Device"))
        XCTAssertFalse(controller.state.isTransitioning)
        spin(0.3)
        XCTAssertEqual(hardware.btfoWrites, [])

        // The route coming back fires no listener; the slow recheck has to notice it.
        hardware.setRoutedElsewhere(false, notify: false)
        waitUntil("engaged once the AirPods are back") {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    // The iPhone takes the AirPods while we're engaged and the Mac keeps a visible 'hnet' device.
    func testAnotherDeviceTakingOverReleasesThenReengagesWhenTheAirPodsComeBack() {
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        hardware.setRoutedElsewhere(true)
        waitUntil("let go for the other device") {
            controller.state == .waitingForOtherDevice && !self.keeper.isHolding && self.hardware.btfoWrites == [1, 0]
        }
        let events = hardware.recordedEvents
        guard let stop = index(of: "keeper.stop", in: events),
              let release = index(of: "btfo=0", in: events, after: stop)
        else {
            return XCTFail("Unexpected transition order: \(events)")
        }
        XCTAssertLessThan(stop, release)

        hardware.setRoutedElsewhere(false)
        waitUntil("re-engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
        XCTAssertFalse(hardware.recordedEvents.contains { $0.contains("ignored") })
    }

    // The route goes to another device right after btfo=1, before 'avcp' reaches 'tsco'.
    func testLosingTheRouteMidEngageDoesNotStickOnSwitching() {
        hardware.scoDelay = 0.3
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("btfo=1 sent") { self.hardware.btfoWrites == [1] }
        hardware.setRoutedElsewhere(true)
        waitUntil("waiting for the other device instead of Switching…") {
            controller.state == .waitingForOtherDevice
        }

        hardware.setRoutedElsewhere(false, notify: false)
        waitUntil("engaged once the AirPods are back") {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.profileName, "tsco")
    }

    func testEngineSendsNothingWhileAnotherDeviceOwnsTheAirPods() {
        hardware.setRoutedElsewhere(true)
        let volume = StereoHFPVolumeController(hardware: hardware, config: Self.fastVolumeConfig)
        let engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: keeper,
            volume: volume,
            timing: Self.timing,
            queue: DispatchQueue(label: "test.engine")
        )
        engine.noteRequest(generation: 1)

        let done = expectation(description: "engage outcome")
        engine.engage(
            outputID: ScriptedHeadsetHardware.outputID,
            inputID: ScriptedHeadsetHardware.inputID,
            holdInput: true,
            generation: 1
        ) { outcome in
            XCTAssertEqual(outcome, .routedElsewhere)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(hardware.btfoWrites, [])
        XCTAssertFalse(keeper.isHolding)
    }

    func testLandingInLowStereoRecoversOnceWhenOutputIsIdle() {
        hardware.forcedLowStereoEngages = 1
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("recovered to 48 kHz", timeout: 5) {
            controller.state == .activeHighStereo && self.hardware.btfoWrites == [1, 0, 1]
        }
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertFalse(hardware.recordedEvents.contains { $0.contains("ignored") })
    }

    func testLowStereoRecoveryRunsAtMostOncePerEnable() {
        hardware.forcedLowStereoEngages = 2
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("settles in Low Stereo after one recovery", timeout: 5) {
            controller.state == .activeLowOrDegraded(sampleRate: 24_000) && self.hardware.btfoWrites == [1, 0, 1]
        }
        hardware.fireListeners()
        spin(0.5)
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
    }

    func testListenerStormCoalescesIntoFewScansOffMainThread() {
        hardware.discoveryDelay = 0.05
        let controller = makeController()
        let before = hardware.discoveries

        for _ in 0..<50 {
            hardware.fireListeners()
            controller.refreshDevices()
        }
        spin(0.4)

        // One scan in flight plus one pending rescan.
        XCTAssertLessThanOrEqual(hardware.discoveries - before, 2)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testShutdownReleasesSynchronously() {
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        controller.shutdownForTermination()

        let events = hardware.recordedEvents
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
        XCTAssertFalse(keeper.isHolding)
        XCTAssertFalse(events.contains { $0.contains("ignored") }, "\(events)")
    }

    func testCaseReconnectAdoptsAlreadyActiveHighStereoSCO() {
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }
        XCTAssertEqual(hardware.btfoWrites, [1])

        // AirPods go into the case: device disappears while btfo=1 stays latched in BTAudioHALPlugin.
        hardware.setConnected(false)
        waitUntil("disconnected") { controller.state == .noSupportedDevice && !controller.isKeeperHolding }

        // AirPods come back out still in 48 kHz SCO, with the input shim initially absent.
        hardware.setInputPresent(false)
        hardware.setInputRunning(false)
        hardware.setConnected(true)
        waitUntil("adopted High Stereo on reconnect") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1])

        // Once the input shim appears, InputKeeper starts automatically.
        hardware.setInputPresent(true)
        waitUntil("keeper resumed after reconnect") { controller.isKeeperHolding }
        XCTAssertEqual(hardware.btfoWrites, [1])

        // Disabling later still sends btfo=0 because the adopted session is tracked as engaged.
        controller.isEnabled = false
        waitUntil("released cleanly") { controller.state == .off }
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
    }

    func testOrphanedIdleLowSCOClearsBtfoAndRecoversHighStereo() {
        hardware.setProfile(.sco, sampleRate: 24_000)
        hardware.setInputRunning(false)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("cleared idle SCO and engaged High Stereo", timeout: 5) {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
    }

    func testExternalMicInLowSCOWaitsForA2DP() {
        hardware.setProfile(.sco, sampleRate: 16_000)
        hardware.setInputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("waits for active external mic session") { controller.state == .pendingMicReset }
        XCTAssertEqual(hardware.btfoWrites, [])

        // External call finishes and macOS drops back to A2DP.
        hardware.setInputRunning(false)
        hardware.setProfile(.a2dp, sampleRate: 48_000)
        waitUntil("engages High Stereo after call ends") {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1])
    }

    func testExternalMicEndingWithIdleLowSCOCyclesBtfoToBreakHangTimer() {
        // After Battery Saver releases (btfo=0), currFormat is already 0 when an external app
        // opens the mic into 24 kHz SCO. Once the external mic stops, a bare btfo=0 would be
        // ignored by BTAudioHALPlugin; cycling btfo 1 -> 0 tears down eSCO immediately.
        let controller = makeController()
        controller.applyPreset(.batterySaver)
        controller.isEnabled = true
        waitUntil("engaged 48 kHz") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        let t0 = Date()
        controller.evaluateIdleState(now: t0, userIdleSeconds: 5, externalMicActive: true)
        controller.evaluateIdleState(now: t0.addingTimeInterval(16 * 60), userIdleSeconds: 5, externalMicActive: false)
        waitUntil("paused in Mic Idle with btfo=0") {
            controller.state == .pausedForIdleOrLock(reason: "Mic Idle") && self.hardware.profileName == "tacl"
        }
        XCTAssertEqual(hardware.btfoWrites, [1, 0])

        // External mic opens directly into 24 kHz SCO while currFormat is still 0.
        hardware.setInputRunning(true)
        hardware.setProfile(.sco, sampleRate: 24_000)
        controller.evaluateIdleState(now: t0.addingTimeInterval(17 * 60), userIdleSeconds: 1, externalMicActive: true)
        waitUntil("parks in pendingMicReset while external mic runs") { controller.state == .pendingMicReset }
        XCTAssertEqual(hardware.btfoWrites, [1, 0])

        // External mic stops, but BTAudioHALPlugin holds idle 24 kHz SCO on its ~2s hang timer.
        hardware.setInputRunning(false)
        hardware.fireListeners()
        waitUntil("breaks out of idle 24 kHz SCO and engages 48 kHz", timeout: 5) {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1, 0, 1])
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        XCTAssertFalse(hardware.recordedEvents.contains("btfo=0 ignored (currFormat already 0)"))
    }

    func testExternalMicEndingWithLatchedSCORetriesAndRecovers() {
        hardware.setProfile(.sco, sampleRate: 16_000)
        hardware.setInputRunning(true)
        let controller = makeController()

        controller.isEnabled = true
        waitUntil("waits for active external mic session") { controller.state == .pendingMicReset }
        XCTAssertEqual(hardware.btfoWrites, [])

        // External call ends, but BTAudioHALPlugin stays in 16 kHz SCO because btfo=1 was latched.
        hardware.setInputRunning(false)
        hardware.fireListeners()
        waitUntil("recovers High Stereo once external mic stops", timeout: 5) {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
    }

    // MARK: - Another device owns the AirPods: review follow-ups

    // Headset A is engaged; the user picks headset B, which an iPhone currently owns.
    // A must be released, not left at btfo=1 with InputKeeper running behind B's "In Use" state.
    func testSelectingAHeadsetOwnedElsewhereReleasesTheEngagedOne() {
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("A engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        hardware.connectOtherHeadset(profile: .routedElsewhere)
        controller.selectedOutputUID = "TEST:other"
        waitUntil("A released, B waiting for the other device") {
            controller.state == .waitingForOtherDevice && !self.keeper.isHolding && self.hardware.btfoWrites == [1, 0]
        }
        spin(0.2)
        XCTAssertEqual(hardware.btfoWrites, [1, 0])
        XCTAssertFalse(hardware.recordedEvents.contains { $0.hasPrefix("btfo@other") })
        XCTAssertEqual(controller.state, .waitingForOtherDevice)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    // An unreadable 'avcp' while waiting is not the route coming back: keep waiting, send nothing.
    func testUnreadableProfileWhileWaitingKeepsWaiting() {
        hardware.setRoutedElsewhere(true)
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("waiting for the other device") { controller.state == .waitingForOtherDevice }

        hardware.setProfileReadable(false)
        spin(0.3)
        XCTAssertEqual(controller.state, .waitingForOtherDevice)
        XCTAssertEqual(hardware.btfoWrites, [])

        hardware.setRoutedElsewhere(false, notify: false)
        hardware.setProfileReadable(true, notify: false)
        waitUntil("engaged once 'avcp' reads 'tacl' again") {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    // Engage starts in idle 24 kHz SCO; the route moves to another device during the settle sleep.
    // The engine must read 'avcp' again before writing and send nothing. Reads are scripted:
    // first read, post-settle read, then the pre-write read.
    func testEngineRereadsTheRouteAfterTheIdleSCOSettle() {
        hardware.setProfile(.sco, sampleRate: 24_000)
        hardware.scriptedProfileReads = [
            BluetoothAudioProfile.sco.rawValue,
            BluetoothAudioProfile.routedElsewhere.rawValue,
            BluetoothAudioProfile.routedElsewhere.rawValue
        ]
        let volume = StereoHFPVolumeController(hardware: hardware, config: Self.fastVolumeConfig)
        let engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: keeper,
            volume: volume,
            timing: Self.timing,
            queue: DispatchQueue(label: "test.engine")
        )
        engine.noteRequest(generation: 1)

        let done = expectation(description: "engage outcome")
        engine.engage(
            outputID: ScriptedHeadsetHardware.outputID,
            inputID: ScriptedHeadsetHardware.inputID,
            holdInput: true,
            generation: 1
        ) { outcome in
            XCTAssertEqual(outcome, .routedElsewhere)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(hardware.btfoWrites, [])
        XCTAssertFalse(keeper.isHolding)
    }

    // Battery Saver: the iPhone held the AirPods past the mic idle timeout. When they come back,
    // Airband re-engages and must get a fresh idle window instead of releasing on the next tick.
    func testBatterySaverStartsAFreshIdleWindowWhenTheAirPodsComeBack() {
        let controller = makeController()
        controller.applyPreset(.batterySaver)
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }
        // Last mic use was 16 minutes ago (Battery Saver releases after 15).
        controller.evaluateIdleState(now: Date().addingTimeInterval(-16 * 60), userIdleSeconds: 5, externalMicActive: true)

        hardware.setRoutedElsewhere(true)
        waitUntil("let go for the other device") {
            controller.state == .waitingForOtherDevice && self.hardware.btfoWrites == [1, 0]
        }
        hardware.setRoutedElsewhere(false)
        waitUntil("re-engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        controller.evaluateIdleState(now: Date(), userIdleSeconds: 5, externalMicActive: false)
        spin(0.2)
        XCTAssertEqual(controller.state, .activeHighStereo)
        XCTAssertEqual(hardware.btfoWrites, [1, 0, 1])
    }

    // While waiting for the route, a Bluetooth keyboard blocks Stereo HFP. Engaging isn't possible,
    // so the 'hnet' recheck must stop instead of rescanning every interval, and re-arm afterwards.
    func testWaitingForTheRouteStopsPollingWhileBlockedAndReArmsAfterwards() {
        hardware.setRoutedElsewhere(true)
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("waiting for the other device") { controller.state == .waitingForOtherDevice }

        hardware.setStereoHFPAllowed(false)
        waitUntil("blocked by Bluetooth HID") {
            if case .blockedByBluetoothHID = controller.state { return true }
            return false
        }
        spin(0.2)
        let before = hardware.discoveries
        spin(0.6)
        XCTAssertLessThanOrEqual(hardware.discoveries - before, 1, "kept rescanning for 'hnet' while blocked")

        hardware.setStereoHFPAllowed(true)
        waitUntil("waiting again") { controller.state == .waitingForOtherDevice }
        hardware.setRoutedElsewhere(false, notify: false)
        waitUntil("engaged once the route is back (recheck re-armed)") {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    // Whether BTAudioHALPlugin latches btfo=0 written during 'hnet' is unverified. If it doesn't,
    // the route comes back in 48 kHz SCO with btfo=1 still set, and Airband must adopt it rather
    // than stick on "Switching…".
    func testTakeoverAndReturnWhenBtfoWrittenDuringHnetIsNotLatched() {
        hardware.latchesFormatWhileRoutedElsewhere = false
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        hardware.setRoutedElsewhere(true)
        waitUntil("let go for the other device") {
            controller.state == .waitingForOtherDevice && !self.keeper.isHolding && self.hardware.btfoWrites == [1, 0]
        }
        hardware.setRoutedElsewhere(false)
        waitUntil("back in 48 kHz High Stereo", timeout: 5) {
            controller.state == .activeHighStereo && controller.isKeeperHolding
        }
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
        spin(0.2)
        XCTAssertEqual(hardware.btfoWrites, [1, 0], "adopted without another btfo=1")

        controller.isEnabled = false
        waitUntil("adopted session released on disable") { self.hardware.btfoWrites == [1, 0, 0] }
    }

    // Fake fidelity: a delayed btfo=1 reconfigure that a later btfo=0 superseded must not decide
    // the profile the route comes back in.
    func testFakeDropsASupersededReconfigure() {
        hardware.scoDelay = 0.2
        hardware.setRoutedElsewhere(false)
        hardware.setBluetoothFormat(ScriptedHeadsetHardware.outputID, format: BluetoothAudioProperty.formatStereoHFP)
        hardware.setRoutedElsewhere(true, notify: false)
        hardware.setBluetoothFormat(ScriptedHeadsetHardware.outputID, format: BluetoothAudioProperty.formatA2DP)
        spin(0.35)
        hardware.setRoutedElsewhere(false, notify: false)
        XCTAssertEqual(hardware.profileName, "tacl")
        XCTAssertEqual(hardware.currentSampleRate, 48_000)
    }
}
