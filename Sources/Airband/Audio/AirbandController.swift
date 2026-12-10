import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import ServiceManagement

enum AirbandModeState: Equatable {
    case off
    case noSupportedDevice
    case enabling
    /// Turned off; btfo=0 and the wait for 'tacl' haven't finished yet.
    case disabling
    case activeHighStereo
    case activeLowOrDegraded(sampleRate: Double)
    case pendingMicReset
    /// Output is playing; btfo=1 now would land in 24 kHz Low Stereo, so wait for a pause.
    case pendingAudioPause
    /// Another device (an iPhone, say) owns the AirPods ('avcp' = 'hnet'). Engages on its own
    /// once the route comes back to this Mac.
    case waitingForOtherDevice
    case pausedForIdleOrLock(reason: String)
    /// The headset supports Stereo HFP but BTAudioHALPlugin reports `shal=0` because a Bluetooth
    /// keyboard/mouse/controller is connected. Re-engages on its own once `shal` returns to 1.
    case blockedByBluetoothHID(devices: [String])

    var badgeText: String {
        switch self {
        case .off: return L10n.text("Off")
        case .noSupportedDevice: return L10n.text("No AirPods")
        case .enabling: return L10n.text("Switching…")
        case .disabling: return L10n.text("Turning Off…")
        case .activeHighStereo: return L10n.text("48 kHz High Stereo")
        case .activeLowOrDegraded(let rate):
            if rate > 0 && rate <= 16_000 {
                return L10n.text("Mono (HID/Legacy)")
            } else if rate > 0 {
                return L10n.format("%d kHz Stereo", Int((rate / 1000.0).rounded()))
            }
            return L10n.text("Active")
        case .pendingMicReset: return L10n.text("Pending Mic Idle")
        case .pendingAudioPause: return L10n.text("Pause audio for 48 kHz")
        case .waitingForOtherDevice: return L10n.text("In Use on Another Device")
        case .pausedForIdleOrLock(let reason): return L10n.format("Paused (%@)", L10n.text(reason))
        case .blockedByBluetoothHID: return L10n.text("Blocked by BT HID")
        }
    }

    /// CoreAudio/Bluetooth is mid-switch; the menu shows a spinner.
    var isTransitioning: Bool {
        switch self {
        case .enabling, .disabling: return true
        default: return false
        }
    }

    var isActivelyEngaged: Bool {
        switch self {
        case .enabling, .activeHighStereo, .activeLowOrDegraded:
            return true
        case .off, .disabling, .noSupportedDevice, .pendingMicReset, .pendingAudioPause, .waitingForOtherDevice,
             .pausedForIdleOrLock, .blockedByBluetoothHID:
            return false
        }
    }
}

enum IdleTimeoutOption: Int, CaseIterable, Identifiable {
    case never = 0
    case fiveMinutes = 5
    case tenMinutes = 10
    case thirtyMinutes = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .never: return L10n.text("Never")
        case .fiveMinutes: return L10n.text("5 min")
        case .tenMinutes: return L10n.text("10 min")
        case .thirtyMinutes: return L10n.text("30 min")
        }
    }
}

enum IdlePauseMode: String, CaseIterable, Identifiable {
    case off
    case userActivity
    case micActivity

    var id: String { rawValue }
}

enum AirbandPreset: String, CaseIterable, Identifiable {
    case balanced
    case alwaysReady
    case batterySaver

    var id: String { rawValue }

    var title: String {
        switch self {
        case .balanced: return L10n.text("Balanced")
        case .alwaysReady: return L10n.text("Always Ready")
        case .batterySaver: return L10n.text("Battery Saver")
        }
    }

    var menuSubtitle: String {
        switch self {
        case .balanced: return L10n.text("Pause after 10 min away")
        case .alwaysReady: return L10n.text("Stay active while awake")
        case .batterySaver: return L10n.text("Pause 15 min after mic use")
        }
    }

    var summary: String {
        switch self {
        case .balanced:
            return L10n.text("Ready at your desk. Switches back to Normal Audio after 10 min away or on sleep.")
        case .alwaysReady:
            return L10n.text("Stays in High Stereo whenever your Mac is awake. Never a cold start.")
        case .batterySaver:
            return L10n.text("Returns to Normal Audio 15 min after mic use. First wake takes ~1 s, then <100 ms while active.")
        }
    }

    var tradeoff: String {
        switch self {
        case .balanced:
            return L10n.text("Good idle battery · <100 ms mic at desk")
        case .alwaysReady:
            return L10n.text("Lower idle battery · High Stereo · stem squeeze mutes")
        case .batterySaver:
            return L10n.text("Best idle battery · Normal Audio · first mic wake ~1 s")
        }
    }

    var symbolName: String {
        switch self {
        case .balanced: return "slider.horizontal.3"
        case .alwaysReady: return "bolt.fill"
        case .batterySaver: return "leaf.fill"
        }
    }
}

@MainActor
final class AirbandController {
    var onStateChange: (() -> Void)?
    private var stateObservers: [UUID: () -> Void] = [:]
    private var pendingStateNotification = false

    @discardableResult
    func addStateObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        stateObservers[id] = observer
        return id
    }

    func removeStateObserver(_ id: UUID) {
        stateObservers.removeValue(forKey: id)
    }

    private(set) var headsets: [BluetoothHeadsetDevice] = [] {
        didSet { if headsets != oldValue { notifyStateChange() } }
    }
    private(set) var selectedHeadset: BluetoothHeadsetDevice? {
        didSet { if selectedHeadset != oldValue { notifyStateChange() } }
    }
    private(set) var state: AirbandModeState = .noSupportedDevice {
        didSet { if state != oldValue { notifyStateChange() } }
    }
    private(set) var isKeeperHolding: Bool = false {
        didSet {
            if isKeeperHolding { lateKeeperAttempts = 0 }
            if isKeeperHolding != oldValue { notifyStateChange() }
        }
    }
    private(set) var micAuthStatus: AVAuthorizationStatus {
        didSet { if micAuthStatus != oldValue { notifyStateChange() } }
    }
    private(set) var launchAtLogin: Bool = false {
        didSet { if launchAtLogin != oldValue { notifyStateChange() } }
    }
    /// Names of connected Bluetooth keyboards/mice/controllers, fetched only while the selected
    /// headset is HID-blocked or in 16 kHz mono.
    private(set) var connectedHIDDevices: [String] = [] {
        didSet { if connectedHIDDevices != oldValue { notifyStateChange() } }
    }

    var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.isEnabled)
            if isEnabled != oldValue {
                handleToggleChanged()
                notifyStateChange()
            }
        }
    }

    var prewarmMic: Bool {
        didSet {
            defaults.set(prewarmMic, forKey: Keys.prewarmMic)
            if prewarmMic != oldValue {
                handlePrewarmChanged()
                notifyStateChange()
            }
        }
    }

    var autoEnableOnConnect: Bool {
        didSet {
            defaults.set(autoEnableOnConnect, forKey: Keys.autoEnableOnConnect)
        }
    }

    /// Release High Stereo when the Mac goes to sleep (default on).
    var pauseOnSleep: Bool {
        didSet {
            defaults.set(pauseOnSleep, forKey: Keys.pauseOnSleep)
            if pauseOnSleep != oldValue { recomputeState() }
        }
    }

    /// Release High Stereo when the screen locks (default off, so locking
    /// doesn't drop you out of High Stereo mid-call or mid-song).
    var pauseOnScreenLock: Bool {
        didSet {
            defaults.set(pauseOnScreenLock, forKey: Keys.pauseOnScreenLock)
            if pauseOnScreenLock != oldValue { recomputeState() }
        }
    }

    var deferReleaseWhilePlaying: Bool {
        didSet {
            defaults.set(deferReleaseWhilePlaying, forKey: Keys.deferReleaseWhilePlaying)
            if deferReleaseWhilePlaying != oldValue { notifyStateChange() }
        }
    }

    var idleTimeout: IdleTimeoutOption {
        didSet {
            defaults.set(idleTimeout.rawValue, forKey: Keys.idleTimeout)
            if idleTimeout != oldValue {
                if idleTimeout == .never {
                    if idlePauseMode == .userActivity {
                        idlePauseMode = .off
                    }
                } else if idlePauseMode == .off {
                    idlePauseMode = .userActivity
                }
                notifyStateChange()
            }
        }
    }

    var idlePauseMode: IdlePauseMode {
        didSet {
            defaults.set(idlePauseMode.rawValue, forKey: Keys.idlePauseMode)
            if idlePauseMode != oldValue {
                pendingMicIdleRelease = false
                if idlePauseMode == .micActivity {
                    lastExternalMicActivityDate = Date()
                }
                if idlePauseMode == .off && isIdlePaused {
                    isIdlePaused = false
                    idlePauseReason = "Idle"
                    refreshDevices()
                }
                notifyStateChange()
            }
        }
    }

    /// Post-mic keepalive window (minutes) used in `.micActivity` (Battery Saver) mode.
    var micIdleTimeoutMinutes: Int {
        didSet {
            defaults.set(micIdleTimeoutMinutes, forKey: Keys.micIdleTimeoutMinutes)
            if micIdleTimeoutMinutes != oldValue { notifyStateChange() }
        }
    }

    /// Maximum time `Keep Active While Playing` defers an idle release before assuming a stuck silent stream.
    static let maxPlayingDeferralSeconds: TimeInterval = 30 * 60

    var activePreset: AirbandPreset? {
        guard pauseOnSleep, !pauseOnScreenLock, prewarmMic else { return nil }
        switch idlePauseMode {
        case .off:
            return idleTimeout == .never ? .alwaysReady : nil
        case .userActivity:
            return (idleTimeout == .tenMinutes && deferReleaseWhilePlaying) ? .balanced : nil
        case .micActivity:
            return (micIdleTimeoutMinutes == 15 && deferReleaseWhilePlaying) ? .batterySaver : nil
        }
    }

    var activePresetLabel: String {
        activePreset?.title ?? L10n.text("Custom")
    }

    func applyPreset(_ preset: AirbandPreset) {
        isIdlePaused = false
        idlePauseReason = "Idle"
        pendingMicIdleRelease = false
        pauseOnSleep = true
        pauseOnScreenLock = false
        prewarmMic = true

        switch preset {
        case .balanced:
            idlePauseMode = .userActivity
            idleTimeout = .tenMinutes
            deferReleaseWhilePlaying = true
        case .alwaysReady:
            idlePauseMode = .off
            idleTimeout = .never
            deferReleaseWhilePlaying = true
        case .batterySaver:
            idlePauseMode = .micActivity
            idleTimeout = .tenMinutes
            micIdleTimeoutMinutes = 15
            deferReleaseWhilePlaying = true
            lastExternalMicActivityDate = Date()
        }
        EventLog.shared.log("Applied preset: \(public: preset.rawValue)")
        notifyStateChange()
        if isEnabled {
            refreshDevices()
        }
    }

    var hasCompletedOnboarding: Bool {
        get { defaults.bool(forKey: Keys.hasCompletedOnboarding) }
        set {
            defaults.set(newValue, forKey: Keys.hasCompletedOnboarding)
            notifyStateChange()
        }
    }

    /// True on fresh installs (no prior Airband preferences saved). Existing users aren't interrupted on upgrade.
    let shouldShowOnboardingOnLaunch: Bool

    var showMenuBarBadge: Bool {
        didSet {
            defaults.set(showMenuBarBadge, forKey: Keys.showMenuBarBadge)
            if showMenuBarBadge != oldValue { notifyStateChange() }
        }
    }

    var selectedOutputUID: String? {
        didSet {
            defaults.set(selectedOutputUID, forKey: Keys.selectedOutputUID)
            refreshDevices()
        }
    }

    private func notifyStateChange() {
        guard (onStateChange != nil || !stateObservers.isEmpty), !pendingStateNotification else { return }
        pendingStateNotification = true
        // DispatchQueue.main fires during .eventTracking too, so live menu rows still update while open.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingStateNotification = false
                self.onStateChange?()
                for observer in self.stateObservers.values {
                    observer()
                }
            }
        }
    }

    private enum Keys {
        static let isEnabled = "Airband.isEnabled"
        static let prewarmMic = "Airband.prewarmMic"
        static let autoEnableOnConnect = "Airband.autoEnableOnConnect"
        static let pauseOnSleep = "Airband.pauseOnSleep"
        static let pauseOnScreenLock = "Airband.pauseOnScreenLock"
        static let deferReleaseWhilePlaying = "Airband.deferReleaseWhilePlaying"
        static let idleTimeout = "Airband.idleTimeout"
        static let idlePauseMode = "Airband.idlePauseMode"
        static let micIdleTimeoutMinutes = "Airband.micIdleTimeoutMinutes"
        static let hasCompletedOnboarding = "Airband.hasCompletedOnboarding"
        static let showMenuBarBadge = "Airband.showMenuBarBadge"
        static let selectedOutputUID = "Airband.selectedOutputUID"
    }

    private let defaults: UserDefaults
    private let hardware: BluetoothAudioHardwareProviding
    private let timing: HighStereoTimingConfig
    private let micAuthorization: () -> AVAuthorizationStatus
    private let volumeController: StereoHFPVolumeController
    private let engine: HighStereoTransitionEngine
    /// btfo writes and InputKeeper start/stop, serialized by `engine`.
    private let hardwareQueue: DispatchQueue
    /// Device scans and listener (re)registration; kept off `hardwareQueue` so a scan never waits behind a transition.
    private let discoveryQueue = DispatchQueue(label: "codes.kaeden.airband.discovery", qos: .userInitiated)
    private let listenerRegistry: DeviceListenerRegistry

    // Transition bookkeeping (main actor). The engine owns the hardware truth on `hardwareQueue`.
    private var opGeneration: UInt64 = 0
    private var activeBtfoDeviceID: AudioDeviceID = 0
    private var activeInputDeviceID: AudioDeviceID = 0
    private var engageInFlight = false
    private var releasesInFlight = 0
    /// Waiting for another app's mic session to end ('tsco' -> 'tacl') before btfo=1.
    private var pendingDeviceID: AudioDeviceID = 0
    /// True once we observed external input IO running while parked on `pendingDeviceID`.
    private var pendingSawActiveInput = false
    /// Waiting for output playback to stop before btfo=1.
    private var pendingAudioPauseDeviceID: AudioDeviceID = 0
    private var audioPauseRecheck: Task<Void, Never>?
    /// Another device owns this headset ('hnet'); engage once the route comes back.
    private var routedElsewhereDeviceID: AudioDeviceID = 0
    private var routedElsewhereRecheck: Task<Void, Never>?
    /// InputKeeper was skipped because 'avcp' hadn't reached 'tsco'; start it once discovery sees 'tsco'.
    private var keeperDeferredUntilSCO = false
    private var lateKeeperAttempts = 0
    private static let maxLateKeeperAttempts = 3
    private var keeperStartInFlight = false
    private var micPermissionRequestInFlight = false
    private var lowStereoRecoveryUsed = false
    private var lowStereoLoggedForGeneration: UInt64?
    private var busyEngageAwaitingHighStereo = false
    private var busyEngageFailedUIDs: Set<String> = []

    private var discoveryInFlight = false
    private var discoveryPending = false

    private var isScreenLocked = false
    private var isSleeping = false
    private var isIdlePaused = false
    private var idlePauseReason = "Idle"
    private var lastExternalMicActivityDate = Date()
    private var pendingMicIdleRelease = false
    private var lastKnownExternalMicActive = false

    private var idleTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var lastKnownConnectedUIDs: Set<String> = []

    private let hidLister: BluetoothHIDDeviceListing
    private let hidRefreshInterval: TimeInterval
    private var hidFetchInFlight = false
    private var lastHIDFetch: Date?
    private var wasBlockedByHID = false

    /// - Parameter integratesWithSystem: Pass `false` in tests to skip sleep/lock observers,
    ///   the idle timer and the Launch at Login query.
    /// - Parameter hidRefreshInterval: Minimum time between IORegistry lookups of HID device names.
    init(
        hardware: BluetoothAudioHardwareProviding = CoreAudioBluetoothHardware.shared,
        inputKeeper: InputKeeperControlling = InputKeeper(),
        defaults: UserDefaults = .standard,
        timing: HighStereoTimingConfig = .default,
        volumeConfig: StereoHFPTransitionConfig = .default,
        micAuthorization: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
        integratesWithSystem: Bool = true,
        hidLister: BluetoothHIDDeviceListing = IORegistryBluetoothHIDLister(),
        hidRefreshInterval: TimeInterval = 15
    ) {
        let hadExistingPrefs = [
            Keys.isEnabled,
            Keys.prewarmMic,
            Keys.autoEnableOnConnect,
            Keys.pauseOnSleep,
            Keys.pauseOnScreenLock,
            Keys.deferReleaseWhilePlaying,
            Keys.idleTimeout,
            Keys.idlePauseMode,
            Keys.selectedOutputUID
        ].contains { defaults.object(forKey: $0) != nil }

        func boolPref(_ key: String, default fallback: Bool) -> Bool {
            (defaults.object(forKey: key) as? Bool) ?? fallback
        }
        func intPref(_ key: String, default fallback: Int) -> Int {
            (defaults.object(forKey: key) as? Int) ?? fallback
        }

        self.defaults = defaults
        self.hardware = hardware
        self.timing = timing
        self.micAuthorization = micAuthorization
        self.micAuthStatus = micAuthorization()
        self.hidLister = hidLister
        self.hidRefreshInterval = hidRefreshInterval

        let loadedIdleTimeout = IdleTimeoutOption(rawValue: intPref(Keys.idleTimeout, default: IdleTimeoutOption.tenMinutes.rawValue)) ?? .tenMinutes
        let loadedIdleMode: IdlePauseMode
        if let rawMode = defaults.string(forKey: Keys.idlePauseMode),
           let parsed = IdlePauseMode(rawValue: rawMode) {
            loadedIdleMode = parsed
        } else {
            loadedIdleMode = loadedIdleTimeout == .never ? .off : .userActivity
        }

        let completedFlag = defaults.object(forKey: Keys.hasCompletedOnboarding) as? Bool
        if completedFlag == nil && hadExistingPrefs {
            defaults.set(true, forKey: Keys.hasCompletedOnboarding)
            self.shouldShowOnboardingOnLaunch = false
        } else {
            self.shouldShowOnboardingOnLaunch = !(completedFlag ?? false)
        }

        self.isEnabled = boolPref(Keys.isEnabled, default: false)
        self.prewarmMic = boolPref(Keys.prewarmMic, default: true)
        self.autoEnableOnConnect = boolPref(Keys.autoEnableOnConnect, default: false)
        self.pauseOnSleep = boolPref(Keys.pauseOnSleep, default: true)
        self.pauseOnScreenLock = boolPref(Keys.pauseOnScreenLock, default: false)
        self.deferReleaseWhilePlaying = boolPref(Keys.deferReleaseWhilePlaying, default: true)
        self.idleTimeout = loadedIdleTimeout
        self.idlePauseMode = loadedIdleMode
        self.micIdleTimeoutMinutes = max(1, intPref(Keys.micIdleTimeoutMinutes, default: 15))
        self.showMenuBarBadge = boolPref(Keys.showMenuBarBadge, default: false)
        self.selectedOutputUID = defaults.string(forKey: Keys.selectedOutputUID)

        let hwQueue = Self.makeHardwareQueue()
        self.hardwareQueue = hwQueue
        let volume = StereoHFPVolumeController(hardware: hardware, config: volumeConfig)
        self.volumeController = volume
        self.engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: inputKeeper,
            volume: volume,
            timing: timing,
            queue: hwQueue
        )
        self.listenerRegistry = DeviceListenerRegistry(hardware: hardware, listenerQueue: Self.makeListenerQueue())

        if integratesWithSystem {
            self.launchAtLogin = SMAppService.mainApp.status == .enabled
        }

        inputKeeper.onDeviceDied = { [weak self] deadID in
            Task { @MainActor in
                self?.handleInputDeviceDied(deadID)
            }
        }

        listenerRegistry.onChange = { [weak self] in
            Task { @MainActor in
                self?.refreshDevices()
            }
        }
        let registry = listenerRegistry
        discoveryQueue.async {
            registry.installSystemListeners()
        }

        if integratesWithSystem {
            installLifecycleObservers()
            startIdleTimer()
        }

        // The first scan's results engage automatically if Airband was left on.
        refreshDevices()
    }

    /// Lightweight initializer for SwiftUI previews and snapshot rendering (no CoreAudio listeners).
    init(
        previewHeadset: BluetoothHeadsetDevice?,
        previewState: AirbandModeState,
        previewEnabled: Bool,
        previewKeeperHolding: Bool
    ) {
        self.defaults = .standard
        self.hardware = CoreAudioBluetoothHardware.shared
        self.timing = .default
        self.micAuthorization = { .authorized }
        self.micAuthStatus = .authorized
        self.hidLister = IORegistryBluetoothHIDLister()
        self.hidRefreshInterval = 15
        self.isEnabled = previewEnabled
        self.prewarmMic = true
        self.autoEnableOnConnect = true
        self.pauseOnSleep = true
        self.pauseOnScreenLock = false
        self.deferReleaseWhilePlaying = true
        self.idleTimeout = .tenMinutes
        self.idlePauseMode = .userActivity
        self.micIdleTimeoutMinutes = 15
        self.shouldShowOnboardingOnLaunch = false
        self.showMenuBarBadge = false
        self.selectedOutputUID = previewHeadset?.outputUID
        let hwQueue = Self.makeHardwareQueue()
        self.hardwareQueue = hwQueue
        let volume = StereoHFPVolumeController(hardware: hardware)
        self.volumeController = volume
        self.engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: InputKeeper(),
            volume: volume,
            timing: .default,
            queue: hwQueue
        )
        self.listenerRegistry = DeviceListenerRegistry(hardware: hardware, listenerQueue: Self.makeListenerQueue())
        self.launchAtLogin = false
        self.headsets = previewHeadset.map { [$0] } ?? []
        self.selectedHeadset = previewHeadset
        self.state = previewState
        self.isKeeperHolding = previewKeeperHolding
    }

    // MARK: - Public Actions

    func refreshMicrophoneAuthorizationStatus() {
        micAuthStatus = micAuthorization()
    }

    func requestMicrophonePermission() {
        guard !micPermissionRequestInFlight else { return }
        micPermissionRequestInFlight = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                self.micPermissionRequestInFlight = false
                self.micAuthStatus = self.micAuthorization()
                EventLog.shared.log("Microphone permission \(public: granted ? "granted" : "denied")")
                if granted && self.isEnabled && self.prewarmMic && self.activeBtfoDeviceID != 0 && !self.engageInFlight {
                    self.startKeeperForCurrentDevice()
                }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            EventLog.shared.log("Launch at login \(public: launchAtLogin ? "enabled" : "disabled")")
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            EventLog.shared.log("Launch at login update failed: \(error.localizedDescription)")
        }
    }

    func copyDiagnosticsLog() {
        let dump = EventLog.shared.formattedDump()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(dump, forType: .string)
    }

    func clearDiagnosticsLog() {
        EventLog.shared.clear()
    }

    /// Blocks until InputKeeper is stopped and btfo=0 is sent (after any queued transitions), so
    /// AirPods aren't left in Stereo HFP when the app quits. Safe to call more than once.
    func shutdownForTermination() {
        EventLog.shared.log("App terminating; cleaning up Stereo HFP")
        bumpGeneration()
        cancelAudioPauseRecheck()
        let inputID = activeInputDeviceID
        activeBtfoDeviceID = 0
        activeInputDeviceID = 0
        engageInFlight = false
        engine.shutdownSynchronously(inputID: inputID)
        volumeController.reset()
    }

    // MARK: - Device Discovery

    /// Schedules a device scan on `discoveryQueue` and publishes the result on the main actor.
    /// Bursts collapse to at most one scan in flight plus one pending rescan.
    func refreshDevices() {
        if discoveryInFlight {
            discoveryPending = true
            return
        }
        discoveryInFlight = true

        let hw = hardware
        let registry = listenerRegistry
        let preferredUID = selectedOutputUID
        let checkExternalMic = (idlePauseMode == .micActivity)
        let ownPID = getpid()
        discoveryQueue.async { [weak self] in
            let (discovered, externalMic): ([BluetoothHeadsetDevice], Bool) = autoreleasepool {
                let found = hw.discoverBluetoothHeadsets()
                registry.observe(Self.resolveSelection(in: found, preferredUID: preferredUID))
                let micBusy = checkExternalMic ? hw.isExternalMicActive(excludingPID: ownPID) : false
                return (found, micBusy)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishDiscovery(discovered, externalMicActive: externalMic)
                }
            }
        }
    }

    private nonisolated static func resolveSelection(
        in discovered: [BluetoothHeadsetDevice],
        preferredUID: String?
    ) -> BluetoothHeadsetDevice? {
        if let uid = preferredUID, let matched = discovered.first(where: { $0.outputUID == uid }) {
            return matched
        }
        return discovered.first
    }

    private func finishDiscovery(_ discovered: [BluetoothHeadsetDevice], externalMicActive: Bool) {
        discoveryInFlight = false
        lastKnownExternalMicActive = externalMicActive
        applyDiscovery(discovered)
        if discoveryPending {
            discoveryPending = false
            refreshDevices()
        }
    }

    private func applyDiscovery(_ discovered: [BluetoothHeadsetDevice]) {
        let currentUIDs = Set(discovered.map(\.outputUID))
        let newlyConnected = currentUIDs.subtracting(lastKnownConnectedUIDs)
        lastKnownConnectedUIDs = currentUIDs

        headsets = discovered
        selectedHeadset = Self.resolveSelection(in: discovered, preferredUID: selectedOutputUID)
        micAuthStatus = micAuthorization()

        // Clean up if our previously active btfo device disappeared
        if activeBtfoDeviceID != 0 && !discovered.contains(where: { $0.outputDeviceID == activeBtfoDeviceID }) {
            EventLog.shared.log("Active Stereo HFP device \(activeBtfoDeviceID) disconnected")
            let goneID = activeBtfoDeviceID
            bumpGeneration()
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            engageInFlight = false
            busyEngageAwaitingHighStereo = false
            keeperStartInFlight = false
            isKeeperHolding = false
            engine.forget(outputID: goneID)
        }
        if pendingDeviceID != 0 && !discovered.contains(where: { $0.outputDeviceID == pendingDeviceID }) {
            pendingDeviceID = 0
            pendingSawActiveInput = false
        }
        if pendingAudioPauseDeviceID != 0 && !discovered.contains(where: { $0.outputDeviceID == pendingAudioPauseDeviceID }) {
            pendingAudioPauseDeviceID = 0
            cancelAudioPauseRecheck()
        }

        handleHIDBlocking()

        if idlePauseMode == .micActivity && isEnabled {
            if let headset = selectedHeadset,
               headset.canUseStereoHFP,
               newlyConnected.contains(headset.outputUID) {
                lastExternalMicActivityDate = Date()
                pendingMicIdleRelease = false
                if isIdlePaused {
                    EventLog.shared.log("Headset \(headset.name) connected; waking from Mic Idle")
                    isIdlePaused = false
                    idlePauseReason = "Idle"
                }
            }
            if lastKnownExternalMicActive {
                lastExternalMicActivityDate = Date()
                pendingMicIdleRelease = false
                if isIdlePaused {
                    EventLog.shared.log("External mic activity detected; waking from Mic Idle")
                    isIdlePaused = false
                    idlePauseReason = "Idle"
                }
            } else if pendingMicIdleRelease,
                      activeBtfoDeviceID != 0,
                      let headset = selectedHeadset,
                      !headset.isOutputRunning {
                pendingMicIdleRelease = false
                isIdlePaused = true
                idlePauseReason = "Mic Idle"
                disengage(reason: "audio paused after \(micIdleTimeoutMinutes)m without mic use")
                return
            }
        }

        // Auto-enable when supported AirPods connect
        if autoEnableOnConnect && !isEnabled,
           let headset = selectedHeadset,
           headset.canUseStereoHFP,
           newlyConnected.contains(headset.outputUID) {
            EventLog.shared.log("Auto-enabling High Stereo for newly connected \(headset.name)")
            isEnabled = true
            return
        }

        guard isEnabled, !isPausedForSystemEvent,
              let headset = selectedHeadset, headset.canUseStereoHFP
        else {
            // Engaging isn't possible right now, so stop polling for the route. Unlock, wake,
            // re-enabling and `shal` recovery all rescan and re-arm the wait if it's still 'hnet'.
            clearRoutedElsewhere()
            recomputeState()
            return
        }
        let outputID = headset.outputDeviceID
        let waitingForThisHeadset = routedElsewhereDeviceID == outputID

        // Another device owns the AirPods: btfo=1 can't take effect, and holding the link here
        // only gets in that device's way. Release whatever we hold (this headset, or a previously
        // selected one), and engage again once the route comes back.
        if headset.isRoutedElsewhere {
            let engagingThisHeadset = activeBtfoDeviceID == outputID && engageInFlight
            if activeBtfoDeviceID != 0 && !engagingThisHeadset {
                disengage(
                    reason: activeBtfoDeviceID == outputID
                        ? "another device took over the AirPods"
                        : "switching devices"
                )
            }
            if activeBtfoDeviceID != outputID {
                markRoutedElsewhere(headset)
            }
            recomputeState()
            return
        }
        // An unreadable 'avcp' doesn't mean the route came back; keep waiting (the recheck
        // timer keeps running) until it reads a real profile.
        if waitingForThisHeadset && headset.currentProfileRaw == nil {
            recomputeState()
            return
        }
        if routedElsewhereDeviceID != 0 {
            if waitingForThisHeadset {
                EventLog.shared.log("\(headset.name) is back on this Mac (\(public: headset.profileLabel))")
                // The other device may have held the AirPods past the Battery Saver mic timeout;
                // start a fresh idle window like a reconnect does.
                if idlePauseMode == .micActivity {
                    lastExternalMicActivityDate = Date()
                    pendingMicIdleRelease = false
                }
            }
            clearRoutedElsewhere()
        }

        // Another app's mic session holds 'tsco'; btfo=1 waits until it drops back to A2DP ('tacl')
        // or the external input stops running.
        if pendingDeviceID == outputID {
            if headset.isInputRunning {
                pendingSawActiveInput = true
            }
            if headset.isInA2DP {
                EventLog.shared.log("Mic went idle (returned to A2DP); applying pending btfo=1 on \(headset.name)")
                pendingDeviceID = 0
                pendingSawActiveInput = false
                engage(headset: headset)
            } else if headset.isHighStereo {
                EventLog.shared.log("Device \(headset.name) entered 48 kHz High Stereo; adopting session")
                pendingDeviceID = 0
                pendingSawActiveInput = false
                engage(headset: headset)
            } else if pendingSawActiveInput && !headset.isInputRunning {
                EventLog.shared.log("External mic stopped on \(headset.name); retrying High Stereo engage")
                pendingDeviceID = 0
                pendingSawActiveInput = false
                engage(headset: headset)
            } else {
                recomputeState()
            }
            return
        }

        // Output was playing; engage once DeviceIsRunningSomewhere reports it idle.
        if pendingAudioPauseDeviceID == outputID {
            if headset.isOutputRunning {
                cancelAudioPauseRecheck()
            } else {
                scheduleAudioPauseRecheck()
            }
            recomputeState()
            return
        }

        if activeBtfoDeviceID != outputID {
            // Idle, or the user picked a different headset.
            engage(headset: headset)
            return
        }

        if headset.isHighStereo {
            busyEngageAwaitingHighStereo = false
        }
        adoptLateInputDevice(from: headset)

        if keeperDeferredUntilSCO && headset.isInSCO && !engageInFlight {
            keeperDeferredUntilSCO = false
            if prewarmMic {
                startKeeperForCurrentDevice()
            }
        } else if canRetryLateKeeper(for: headset) {
            lateKeeperAttempts += 1
            EventLog.shared.log("Input device \(activeInputDeviceID) appeared after engage; starting InputKeeper")
            startKeeperForCurrentDevice()
        }

        recoverFromLowStereoIfNeeded(headset)
        recomputeState()
    }

    // MARK: - Bluetooth HID blocking

    /// A connected Bluetooth keyboard/mouse clears `'shal'`. Release Stereo HFP while blocked so the
    /// next scan after `'shal'` returns to 1 runs a clean engage, and fetch the HID names for the menu.
    private func handleHIDBlocking() {
        let headset = selectedHeadset
        let blocked = headset?.isBlockedByHID ?? false

        if blocked != wasBlockedByHID {
            wasBlockedByHID = blocked
            if let headset {
                EventLog.shared.log(
                    blocked
                        ? "Stereo HFP blocked on \(headset.name): a Bluetooth keyboard/mouse is connected (shal=0)"
                        : "Stereo HFP allowed again on \(headset.name) (shal=1)"
                )
            }
            if !blocked {
                lowStereoRecoveryUsed = false
            }
        }

        if blocked, isEnabled,
           activeBtfoDeviceID != 0 || pendingDeviceID != 0 || pendingAudioPauseDeviceID != 0 {
            disengage(reason: "Stereo HFP blocked by Bluetooth HID")
        }

        if blocked || headset?.isDegradedMono == true {
            refreshHIDDevicesIfNeeded()
        } else if !connectedHIDDevices.isEmpty || lastHIDFetch != nil {
            connectedHIDDevices = []
            lastHIDFetch = nil
        }
    }

    /// Reads HID device names from the IORegistry off the main thread, at most once per `hidRefreshInterval`.
    private func refreshHIDDevicesIfNeeded() {
        guard !hidFetchInFlight else { return }
        if let last = lastHIDFetch, Date().timeIntervalSince(last) < hidRefreshInterval {
            return
        }
        hidFetchInFlight = true
        lastHIDFetch = Date()
        let lister = hidLister
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let names = lister.connectedHIDDeviceNames()
            Self.onMain {
                guard let self else { return }
                self.hidFetchInFlight = false
                guard let names else { return }
                let stillRelevant = self.selectedHeadset.map { $0.isBlockedByHID || $0.isDegradedMono } ?? false
                guard stillRelevant, names != self.connectedHIDDevices else { return }
                self.connectedHIDDevices = names
                if !names.isEmpty {
                    EventLog.shared.log("Connected Bluetooth HID: \(names.joined(separator: ", "))")
                }
                self.recomputeState()
            }
        }
    }

    // MARK: - Core State Machine

    private var isPausedForSystemEvent: Bool {
        (pauseOnSleep && isSleeping) || (pauseOnScreenLock && isScreenLocked) || isIdlePaused
    }

    private func handleToggleChanged() {
        isIdlePaused = false
        idlePauseReason = "Idle"
        pendingMicIdleRelease = false
        if isEnabled {
            lastExternalMicActivityDate = Date()
        }
        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        clearRoutedElsewhere()
        if isEnabled {
            lowStereoRecoveryUsed = false
            engageIfPossible()
        } else {
            disengage(reason: "manual toggle off")
        }
    }

    private func handlePrewarmChanged() {
        guard isEnabled, activeBtfoDeviceID != 0, !engageInFlight else { return }
        if prewarmMic {
            lateKeeperAttempts = 0
            startKeeperForCurrentDevice()
        } else {
            keeperDeferredUntilSCO = false
            keeperStartInFlight = false
            engine.stopKeeper { [weak self] in
                Self.onMain { self?.isKeeperHolding = false }
            }
        }
    }

    private func engageIfPossible() {
        guard isEnabled, !isPausedForSystemEvent,
              let headset = selectedHeadset, headset.canUseStereoHFP
        else {
            recomputeState()
            return
        }
        engage(headset: headset)
    }

    private func engage(headset: BluetoothHeadsetDevice) {
        let outputID = headset.outputDeviceID
        guard outputID != 0, headset.canUseStereoHFP else {
            recomputeState()
            return
        }

        // Already engaged (or engaging) on this device
        if activeBtfoDeviceID == outputID {
            if !engageInFlight && prewarmMic && !isKeeperHolding && headset.isInSCO {
                startKeeperForCurrentDevice()
            }
            recomputeState()
            return
        }

        // Release any previous device first; the engine runs the release before this engage.
        if activeBtfoDeviceID != 0 {
            disengage(reason: "switching devices")
        }

        if headset.isRoutedElsewhere {
            markRoutedElsewhere(headset)
            recomputeState()
            return
        }

        let requiresIdleOutput = needsIdleOutput(for: headset)
        if headset.isOutputRunning && requiresIdleOutput {
            if pendingAudioPauseDeviceID != outputID {
                EventLog.shared.log(
                    "Audio is playing on \(headset.name); waiting for playback to pause before btfo=1 so it lands in 48 kHz instead of 24 kHz"
                )
            }
            pendingAudioPauseDeviceID = outputID
            recomputeState()
            return
        }

        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()

        let gen = bumpGeneration()
        let inputID = headset.inputDeviceID ?? 0
        activeBtfoDeviceID = outputID
        activeInputDeviceID = inputID
        engageInFlight = true
        busyEngageAwaitingHighStereo = false
        keeperDeferredUntilSCO = false
        keeperStartInFlight = false
        lateKeeperAttempts = 0
        state = .enabling

        let micAuth = micAuthorization()
        micAuthStatus = micAuth
        if prewarmMic && inputID != 0 && micAuth == .notDetermined {
            requestMicrophonePermission()
        }
        let holdInput = prewarmMic && inputID != 0 && micAuth == .authorized

        EventLog.shared.log(
            "Engaging High Stereo HFP on \(headset.name) (output=\(outputID), input=\(inputID))"
                + (headset.isOutputRunning ? " while audio is playing" : "")
        )

        engine.engage(
            outputID: outputID,
            inputID: inputID,
            holdInput: holdInput,
            allowBusyOutput: !requiresIdleOutput,
            generation: gen
        ) { [weak self] outcome in
            Self.onMain {
                self?.handleEngageOutcome(outcome, outputID: outputID, generation: gen, wantedKeeper: holdInput)
            }
        }
    }

    private func handleEngageOutcome(
        _ outcome: HighStereoEngageOutcome,
        outputID: AudioDeviceID,
        generation gen: UInt64,
        wantedKeeper: Bool
    ) {
        guard gen == opGeneration, activeBtfoDeviceID == outputID else { return }
        engageInFlight = false

        switch outcome {
        case .engaged(let keeperHolding, let reachedSCO, let outputWasBusy):
            let alreadyHighStereo = selectedHeadset?.outputDeviceID == outputID && selectedHeadset?.isHighStereo == true
            busyEngageAwaitingHighStereo = outputWasBusy && !alreadyHighStereo
            isKeeperHolding = keeperHolding
            keeperDeferredUntilSCO = wantedKeeper && !reachedSCO
            refreshDevices()
            for delay in timing.postEngageRefreshDelays {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.opGeneration == gen else { return }
                        self.refreshDevices()
                    }
                }
            }
        case .outputBusy:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            pendingAudioPauseDeviceID = outputID
            refreshDevices()
        case .waitingForA2DP:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            pendingDeviceID = outputID
            pendingSawActiveInput = selectedHeadset?.outputDeviceID == outputID && selectedHeadset?.isInputRunning == true
            EventLog.shared.log("Device \(outputID) is already in SCO; waiting for A2DP before setting btfo=1")
            refreshDevices()
        case .routedElsewhere:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            if let headset = selectedHeadset, headset.outputDeviceID == outputID {
                markRoutedElsewhere(headset)
            }
            refreshDevices()
        case .failed(let status):
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            EventLog.shared.log("Engaging High Stereo on device \(outputID) failed (\(status))")
        case .cancelled:
            break
        }
        recomputeState()
    }

    private func disengage(reason: String) {
        bumpGeneration()
        pendingDeviceID = 0
        pendingSawActiveInput = false
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        clearRoutedElsewhere()
        keeperDeferredUntilSCO = false
        keeperStartInFlight = false
        engageInFlight = false
        busyEngageAwaitingHighStereo = false
        isKeeperHolding = false

        let outputID = activeBtfoDeviceID
        let inputID = activeInputDeviceID
        activeBtfoDeviceID = 0
        activeInputDeviceID = 0

        guard outputID != 0 else {
            engine.stopKeeper {}
            recomputeState()
            return
        }

        EventLog.shared.log("Disengaging High Stereo HFP on device \(outputID) (\(public: reason))")
        releasesInFlight += 1
        engine.release(outputID: outputID, inputID: inputID, reason: reason) { [weak self] in
            Self.onMain {
                guard let self else { return }
                self.releasesInFlight -= 1
                self.refreshDevices()
            }
        }
        recomputeState()
    }

    private func needsIdleOutput(for headset: BluetoothHeadsetDevice) -> Bool {
        busyEngageFailedUIDs.contains(headset.outputUID)
    }

    private func adoptLateInputDevice(from headset: BluetoothHeadsetDevice) {
        if activeInputDeviceID == 0, let inputID = headset.inputDeviceID, inputID != 0 {
            activeInputDeviceID = inputID
        }
    }

    private func canRetryLateKeeper(for headset: BluetoothHeadsetDevice) -> Bool {
        guard prewarmMic, !isKeeperHolding, !keeperStartInFlight, !micPermissionRequestInFlight,
              !engageInFlight, headset.isInSCO,
              activeBtfoDeviceID == headset.outputDeviceID,
              let inputID = headset.inputDeviceID, inputID != 0,
              lateKeeperAttempts < Self.maxLateKeeperAttempts
        else { return false }
        let auth = micAuthorization()
        return auth == .authorized || auth == .notDetermined
    }

    private func startKeeperForCurrentDevice() {
        let outputID = activeBtfoDeviceID
        guard outputID != 0, let inputID = selectedHeadset?.inputDeviceID, inputID != 0 else {
            return
        }
        let auth = micAuthorization()
        micAuthStatus = auth
        switch auth {
        case .authorized:
            guard !keeperStartInFlight else { return }
            keeperStartInFlight = true
            let gen = opGeneration
            engine.startKeeper(outputID: outputID, inputID: inputID) { [weak self] held in
                Self.onMain {
                    guard let self, self.opGeneration == gen else { return }
                    self.keeperStartInFlight = false
                    self.isKeeperHolding = held
                }
            }
        case .notDetermined:
            requestMicrophonePermission()
        case .denied, .restricted:
            EventLog.shared.log("InputKeeper skipped: microphone permission not granted (btfo=1 still active)")
            isKeeperHolding = false
        @unknown default:
            break
        }
    }

    private func handleInputDeviceDied(_ deadID: AudioDeviceID) {
        isKeeperHolding = false
        if activeBtfoDeviceID != 0, activeInputDeviceID == deadID {
            disengage(reason: "input device died")
        } else {
            refreshDevices()
        }
    }

    // MARK: - Output-idle gating and 24 kHz recovery

    private func scheduleAudioPauseRecheck() {
        guard audioPauseRecheck == nil else { return }
        let delay = timing.audioPauseRecheckDelay
        audioPauseRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.audioPauseRecheck = nil
            guard self.isEnabled, !self.isPausedForSystemEvent,
                  let headset = self.selectedHeadset,
                  headset.outputDeviceID == self.pendingAudioPauseDeviceID,
                  !headset.isOutputRunning
            else { return }
            // The engine re-checks output IO on hardwareQueue right before btfo=1.
            EventLog.shared.log("Playback paused on \(headset.name); engaging 48 kHz High Stereo")
            self.engage(headset: headset)
        }
    }

    private func cancelAudioPauseRecheck() {
        audioPauseRecheck?.cancel()
        audioPauseRecheck = nil
    }

    // MARK: - Another device owns the AirPods

    private func markRoutedElsewhere(_ headset: BluetoothHeadsetDevice) {
        pendingDeviceID = 0
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        if routedElsewhereDeviceID != headset.outputDeviceID {
            EventLog.shared.log(
                "Another device owns \(headset.name) ('avcp' = 'hnet'); holding off btfo=1 until the route comes back to this Mac"
            )
        }
        routedElsewhereDeviceID = headset.outputDeviceID
        scheduleRoutedElsewhereRecheck()
    }

    private func clearRoutedElsewhere() {
        routedElsewhereDeviceID = 0
        routedElsewhereRecheck?.cancel()
        routedElsewhereRecheck = nil
    }

    /// The route coming back from another device doesn't reliably fire a property listener,
    /// so rescan on a slow timer while the AirPods are still visible here as 'hnet'.
    private func scheduleRoutedElsewhereRecheck() {
        guard routedElsewhereRecheck == nil else { return }
        let interval = timing.routedElsewhereRecheckInterval
        routedElsewhereRecheck = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                guard self.routedElsewhereDeviceID != 0,
                      self.isEnabled, !self.isPausedForSystemEvent,
                      let headset = self.selectedHeadset, headset.canUseStereoHFP,
                      headset.outputDeviceID == self.routedElsewhereDeviceID
                else {
                    self.routedElsewhereRecheck = nil
                    return
                }
                self.refreshDevices()
            }
        }
    }

    /// If btfo=1 still landed in 24 kHz Low Stereo (output started between our check and Apple's),
    /// cycle once per enable: release -> wait for 'tacl' -> re-engage while output is idle.
    private func recoverFromLowStereoIfNeeded(_ headset: BluetoothHeadsetDevice) {
        guard headset.isLowStereo, !engageInFlight, releasesInFlight == 0 else { return }

        if busyEngageAwaitingHighStereo {
            fallBackToWaitingForPause(headset)
            return
        }

        if lowStereoLoggedForGeneration != opGeneration {
            lowStereoLoggedForGeneration = opGeneration
            EventLog.shared.log(
                "\(headset.name) settled in \(public: headset.formattedSampleRate) Low Stereo, not 48 kHz: BTAudioHALPlugin skips the High Stereo upgrade when output IO is running at btfo=1"
                    + (lowStereoRecoveryUsed ? "; automatic recovery already used this session" : "")
            )
        }
        guard !lowStereoRecoveryUsed else { return }
        if headset.isOutputRunning {
            return
        }
        lowStereoRecoveryUsed = true
        EventLog.shared.log("Output is idle; cycling btfo 1 -> 0 -> 1 on \(headset.name) to recover 48 kHz")
        disengage(reason: "recovering from 24 kHz Low Stereo")
        engage(headset: headset)
    }

    private func fallBackToWaitingForPause(_ headset: BluetoothHeadsetDevice) {
        busyEngageFailedUIDs.insert(headset.outputUID)
        EventLog.shared.log(
            "\(headset.name) landed in \(public: headset.formattedSampleRate) Low Stereo after btfo=1 while audio was playing; releasing and waiting for a pause before retrying"
        )
        disengage(reason: "engage while playing landed in 24 kHz")
        if headset.isOutputRunning {
            pendingAudioPauseDeviceID = headset.outputDeviceID
        } else {
            engage(headset: headset)
        }
    }

    private func recomputeState() {
        if let headset = selectedHeadset, headset.isBlockedByHID {
            state = .blockedByBluetoothHID(devices: connectedHIDDevices)
            return
        }
        guard let headset = selectedHeadset, headset.canUseStereoHFP else {
            state = .noSupportedDevice
            return
        }

        if !isEnabled {
            state = releasesInFlight > 0 ? .disabling : .off
            return
        }

        if pauseOnSleep && isSleeping {
            state = .pausedForIdleOrLock(reason: "Sleep")
            return
        }

        if pauseOnScreenLock && isScreenLocked {
            state = .pausedForIdleOrLock(reason: "Locked")
            return
        }

        if isIdlePaused {
            state = .pausedForIdleOrLock(reason: idlePauseReason)
            return
        }

        if routedElsewhereDeviceID == headset.outputDeviceID {
            state = .waitingForOtherDevice
            return
        }

        if pendingDeviceID == headset.outputDeviceID {
            state = .pendingMicReset
            return
        }

        if pendingAudioPauseDeviceID == headset.outputDeviceID {
            state = .pendingAudioPause
            return
        }

        if activeBtfoDeviceID == headset.outputDeviceID {
            if engageInFlight {
                state = .enabling
            } else if headset.isHighStereo {
                state = .activeHighStereo
            } else if headset.isInSCO {
                state = .activeLowOrDegraded(sampleRate: headset.nominalSampleRate)
            } else {
                state = .enabling
            }
            return
        }

        state = releasesInFlight > 0 ? .enabling : .off
    }

    private nonisolated static func makeHardwareQueue() -> DispatchQueue {
        DispatchQueue(label: "codes.kaeden.airband.hardwareOps", qos: .userInitiated)
    }

    private nonisolated static func makeListenerQueue() -> DispatchQueue {
        DispatchQueue(label: "codes.kaeden.airband.deviceListeners", qos: .userInitiated)
    }

    @discardableResult
    private func bumpGeneration() -> UInt64 {
        opGeneration &+= 1
        engine.noteRequest(generation: opGeneration)
        return opGeneration
    }

    /// Hops to the main actor in FIFO order, so engine completions apply in the order the engine ran them.
    private nonisolated static func onMain(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(body)
        }
    }

    // MARK: - Lifecycle

    private func installLifecycleObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isSleeping = true
                    if self.pauseOnSleep && self.activeBtfoDeviceID != 0 {
                        self.disengage(reason: "system sleep")
                    } else {
                        self.recomputeState()
                    }
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.handleSystemDidWake()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    // Device IDs can change across sleep; the fresh scan re-engages if enabled.
                    self.refreshDevices()
                }
            }
        )

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenLocked = true
                    if self.pauseOnScreenLock && self.activeBtfoDeviceID != 0 {
                        self.disengage(reason: "screen locked")
                    } else {
                        self.recomputeState()
                    }
                }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenLocked = false
                    if self.idlePauseMode != .micActivity {
                        self.isIdlePaused = false
                        self.idlePauseReason = "Idle"
                    }
                    self.refreshDevices()
                }
            }
        )
    }

    func handleSystemDidWake(now: Date = Date()) {
        isSleeping = false
        if idlePauseMode == .micActivity {
            lastExternalMicActivityDate = now
            pendingMicIdleRelease = false
            if isIdlePaused {
                isIdlePaused = false
                idlePauseReason = "Idle"
            }
        }
    }

    private func startIdleTimer() {
        idleTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkUserIdle()
            }
        }
        timer.tolerance = 5.0
        idleTimer = timer
    }

    private func checkUserIdle() {
        if idlePauseMode == .micActivity && isEnabled {
            let hw = hardware
            let ownPID = getpid()
            let userIdle = currentUserIdleSeconds()
            discoveryQueue.async { [weak self] in
                let micActive = hw.isExternalMicActive(excludingPID: ownPID)
                Self.onMain {
                    self?.evaluateIdleState(now: Date(), userIdleSeconds: userIdle, externalMicActive: micActive)
                }
            }
            return
        }
        evaluateIdleState(now: Date(), userIdleSeconds: currentUserIdleSeconds(), externalMicActive: false)
    }

    func evaluateIdleState(
        now: Date = Date(),
        userIdleSeconds: TimeInterval? = nil,
        externalMicActive: Bool? = nil
    ) {
        let idleSeconds = userIdleSeconds ?? currentUserIdleSeconds()
        let micActive = externalMicActive ?? lastKnownExternalMicActive
        lastKnownExternalMicActive = micActive

        guard isEnabled, idlePauseMode != .off else {
            pendingMicIdleRelease = false
            if isIdlePaused {
                isIdlePaused = false
                idlePauseReason = "Idle"
                refreshDevices()
            }
            return
        }

        switch idlePauseMode {
        case .off:
            return

        case .userActivity:
            guard idleTimeout != .never else {
                if isIdlePaused {
                    isIdlePaused = false
                    idlePauseReason = "Idle"
                    refreshDevices()
                }
                return
            }
            let limitSeconds = Double(idleTimeout.rawValue * 60)
            let hardCapSeconds = max(limitSeconds, Self.maxPlayingDeferralSeconds)

            if idleSeconds >= limitSeconds {
                guard activeBtfoDeviceID != 0 else { return }
                if deferReleaseWhilePlaying,
                   idleSeconds < hardCapSeconds,
                   let headset = selectedHeadset,
                   headset.isOutputRunning {
                    EventLog.shared.log("Idle timeout reached, deferring Stereo HFP release while audio is playing")
                    return
                }
                isIdlePaused = true
                idlePauseReason = "Idle"
                let reason = (deferReleaseWhilePlaying && idleSeconds >= hardCapSeconds && selectedHeadset?.isOutputRunning == true)
                    ? "user idle \(Int(hardCapSeconds / 60)) min (audio deferral cap)"
                    : "user idle \(idleTimeout.label)"
                disengage(reason: reason)
            } else if isIdlePaused && idleSeconds < 30.0 {
                EventLog.shared.log("User activity resumed; re-engaging High Stereo HFP")
                isIdlePaused = false
                idlePauseReason = "Idle"
                refreshDevices()
            }

        case .micActivity:
            if micActive {
                lastExternalMicActivityDate = now
                pendingMicIdleRelease = false
                if isIdlePaused {
                    EventLog.shared.log("External mic activity resumed; re-engaging High Stereo HFP")
                    isIdlePaused = false
                    idlePauseReason = "Idle"
                    refreshDevices()
                }
                return
            }

            let micIdleSeconds = now.timeIntervalSince(lastExternalMicActivityDate)
            let micLimitSeconds = Double(max(1, micIdleTimeoutMinutes) * 60)
            guard micIdleSeconds >= micLimitSeconds else { return }
            guard activeBtfoDeviceID != 0 else { return }

            if deferReleaseWhilePlaying,
               idleSeconds < Self.maxPlayingDeferralSeconds,
               let headset = selectedHeadset,
               headset.isOutputRunning {
                if !pendingMicIdleRelease {
                    EventLog.shared.log("No mic activity for \(micIdleTimeoutMinutes)m; waiting for audio pause to release Stereo HFP")
                }
                pendingMicIdleRelease = true
                return
            }

            pendingMicIdleRelease = false
            isIdlePaused = true
            idlePauseReason = "Mic Idle"
            disengage(reason: "no mic activity for \(micIdleTimeoutMinutes)m")
        }
    }

    private func currentUserIdleSeconds() -> TimeInterval {
        let events: [CGEventType] = [
            .keyDown,
            .mouseMoved,
            .leftMouseDown,
            .rightMouseDown,
            .scrollWheel,
            .flagsChanged
        ]
        var minSeconds = TimeInterval.greatestFiniteMagnitude
        for type in events {
            let secs = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if secs < minSeconds {
                minSeconds = secs
            }
        }
        return minSeconds == .greatestFiniteMagnitude ? 0 : minSeconds
    }
}

/// CoreAudio property listeners that trigger rescans. Confined to the controller's `discoveryQueue`,
/// since adding and removing listeners are blocking CoreAudio calls.
private final class DeviceListenerRegistry: @unchecked Sendable {
    private let hardware: BluetoothAudioHardwareProviding
    private let listenerQueue: DispatchQueue
    /// Set once on the main actor before any listener is installed.
    var onChange: (@Sendable () -> Void)?

    private var systemListeners: [CoreAudioListenerToken] = []
    private var deviceListeners: [CoreAudioListenerToken] = []
    private var observedOutputID: AudioDeviceID = 0
    private var observedInputID: AudioDeviceID = 0

    init(hardware: BluetoothAudioHardwareProviding, listenerQueue: DispatchQueue) {
        self.hardware = hardware
        self.listenerQueue = listenerQueue
    }

    func installSystemListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        for sel in [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice
        ] {
            if let token = addListener(objectID: sysObj, selector: sel) {
                systemListeners.append(token)
            }
        }
    }

    func observe(_ headset: BluetoothHeadsetDevice?) {
        let outID = headset?.outputDeviceID ?? 0
        let inID = headset?.inputDeviceID ?? 0
        if outID == observedOutputID && inID == observedInputID {
            return
        }

        deviceListeners.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        observedOutputID = outID
        observedInputID = inID

        if outID != 0 {
            for sel in [
                BluetoothAudioProperty.currentAudioProfile,
                BluetoothAudioProperty.stereoHFPSupported,
                BluetoothAudioProperty.stereoHFPAllowed,
                BluetoothAudioProperty.stereoHFPEnabled,
                kAudioDevicePropertyNominalSampleRate,
                kAudioDevicePropertyDeviceIsRunningSomewhere,
                kAudioDevicePropertyDeviceIsAlive
            ] {
                if let token = addListener(objectID: outID, selector: sel) {
                    deviceListeners.append(token)
                }
            }
        }

        if inID != 0 && inID != outID,
           let token = addListener(objectID: inID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) {
            deviceListeners.append(token)
        }
    }

    private func addListener(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> CoreAudioListenerToken? {
        let address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return hardware.addPropertyListener(objectID: objectID, address: address, queue: listenerQueue) { [weak self] in
            self?.onChange?()
        }
    }
}
