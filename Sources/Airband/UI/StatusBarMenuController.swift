import AppKit
import AVFoundation
import Darwin
import Foundation

/// Native AppKit NSStatusItem + NSMenu UI modeled after macOS 27 Liquid Glass menu bar apps (Tailscale, Control Center):
/// - Full-size 16pt template menu bar icon
/// - Top NSMenuItem custom view with title, live subtitle, and genuine macOS NSSwitch
/// - Live device status row + 100% native NSMenuItem rows and hover-to-open cascading NSMenu submenus
@MainActor
final class StatusBarMenuController: NSObject, NSMenuDelegate {
    private let controller: AirbandController
    private let updater: Updater
    let statusItem: NSStatusItem
    let menu = NSMenu()
    var onOpenOnboarding: (() -> Void)?

    // Created lazily while the menu is open and released once it closes so idle footprint stays minimal.
    private var headerView: MenuHeaderView?
    private var deviceRowView: MenuDeviceRowView?
    private var isMenuOpen = false
    private var awaitingManualUpdateResult = false
    private weak var updateMenuItem: NSMenuItem?
    /// Kept so state changes while the menu is open update these rows in place.
    private weak var prewarmMenuItem: NSMenuItem?
    private weak var contextualMenuItem: NSMenuItem?
    private weak var hidWarningMenuItem: NSMenuItem?

    private struct ButtonAppearanceKey: Equatable {
        let symbolName: String
        let showUpdateDot: Bool
        let showBadge: Bool
        let tag: String?
    }
    private struct IconCacheKey: Hashable {
        let symbolName: String
        let showUpdateDot: Bool
    }
    private var lastButtonAppearance: ButtonAppearanceKey?
    private var statusIconCache: [IconCacheKey: NSImage] = [:]
    private var menuTeardownWorkItem: DispatchWorkItem?
    private var memoryReliefWorkItem: DispatchWorkItem?

    init(controller: AirbandController, updater: Updater) {
        self.controller = controller
        self.updater = updater
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        bindController()
        updateStatusBarButton()
        releaseClosedMenuResources()
        scheduleMemoryPressureRelief(after: 2.0)
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !isMenuOpen else { return }
        menuTeardownWorkItem?.cancel()
        menuTeardownWorkItem = nil
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuTeardownWorkItem?.cancel()
        menuTeardownWorkItem = nil
        isMenuOpen = true
        controller.refreshDevices()
        if headerView == nil || menu.items.count <= 1 {
            rebuildMenu()
        } else {
            syncLiveHeaderAndDeviceViews()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        headerView?.window?.resignKey()
        clearStatusButtonHighlight()
        // Clear again on the next turn in case AppKit's action dispatch or window activation
        // finishes after menuDidClose and leaves the status bar capsule stuck highlighted.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isMenuOpen else { return }
                self.clearStatusButtonHighlight()
            }
        }
        // Wait until menu fade-out and any clicked NSMenuItem action dispatch finish before tearing down.
        menuTeardownWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.releaseClosedMenuResources()
            }
        }
        menuTeardownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func clearStatusButtonHighlight() {
        guard let button = statusItem.button else { return }
        button.highlight(false)
        button.state = .off
        button.isHighlighted = false
    }

    private func releaseClosedMenuResources() {
        guard !isMenuOpen else { return }
        headerView?.window?.resignKey()
        menu.removeAllItems()
        // Keep one lightweight item so statusItem.menu is never empty while closed; menuNeedsUpdate rebuilds on open.
        let quitItem = NSMenuItem(title: L10n.text("Quit Airband"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        headerView = nil
        deviceRowView = nil
        updateMenuItem = nil
        prewarmMenuItem = nil
        contextualMenuItem = nil
        hidWarningMenuItem = nil
        clearStatusButtonHighlight()
        scheduleMemoryPressureRelief(after: 0.5)
    }

    /// Returns freed libmalloc/QuartzCore pages to macOS once UI bursts settle.
    private func scheduleMemoryPressureRelief(after delay: TimeInterval) {
        memoryReliefWorkItem?.cancel()
        let work = DispatchWorkItem {
            malloc_zone_pressure_relief(nil, 0)
        }
        memoryReliefWorkItem = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Reactive Bindings

    private func bindController() {
        controller.onStateChange = { [weak self] in
            guard let self else { return }
            self.updateStatusBarButton()
            self.syncLiveHeaderAndDeviceViews()
        }

        updater.onStatusChange = { [weak self] status in
            guard let self else { return }
            self.updateStatusBarButton(updateStatus: status)
            if let item = self.updateMenuItem {
                self.configureUpdateItem(item, for: status)
            }
            self.presentManualUpdateResultIfNeeded(status)
        }
    }

    private func updateStatusBarButton(updateStatus: UpdateStatus? = nil) {
        guard let button = statusItem.button else { return }
        let showUpdateDot = (updateStatus ?? updater.status).hasUpdate

        let symbolName: String
        switch controller.state {
        case .activeHighStereo:
            symbolName = "waveform.circle.fill"
        case .activeLowOrDegraded(let rate) where rate <= 16_000:
            symbolName = "waveform.badge.exclamationmark"
        default:
            symbolName = "waveform"
        }

        let tag = controller.showMenuBarBadge ? menuBarTag : nil
        let appearance = ButtonAppearanceKey(
            symbolName: symbolName,
            showUpdateDot: showUpdateDot,
            showBadge: controller.showMenuBarBadge,
            tag: tag
        )
        guard appearance != lastButtonAppearance else { return }
        lastButtonAppearance = appearance

        if let image = cachedStatusBarImage(symbolName: symbolName, showUpdateDot: showUpdateDot) {
            button.image = image
            button.imagePosition = controller.showMenuBarBadge ? .imageLeading : .imageOnly
        }

        if let tag {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            ]
            button.attributedTitle = NSAttributedString(string: " \(tag)", attributes: attrs)
        } else {
            button.title = ""
        }
    }

    private func cachedStatusBarImage(symbolName: String, showUpdateDot: Bool) -> NSImage? {
        let key = IconCacheKey(symbolName: symbolName, showUpdateDot: showUpdateDot)
        if let cached = statusIconCache[key] {
            return cached
        }
        // 16pt medium matches standard macOS menu bar icon scale (e.g. Wi-Fi, Sound, Tailscale)
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Airband")?
            .withSymbolConfiguration(config) else {
            return nil
        }
        let image = showUpdateDot ? MenuBarIcon.withUpdateDot(symbol) : MenuBarIcon.fullCanvasTemplate(symbol)
        image.accessibilityDescription = showUpdateDot ? L10n.text("Airband, update available") : "Airband"
        statusIconCache[key] = image
        return image
    }

    private var menuBarTag: String? {
        switch controller.state {
        case .activeHighStereo:
            return "48k"
        case .pendingMicReset, .pendingAudioPause, .enabling, .disabling:
            return "…"
        case .activeLowOrDegraded(let rate):
            return rate <= 16_000 ? "16k" : "24k"
        case .off, .noSupportedDevice, .waitingForOtherDevice, .pausedForIdleOrLock, .blockedByBluetoothHID:
            return nil
        }
    }

    // MARK: - Menu Construction

    private func rebuildMenu() {
        menu.removeAllItems()
        updateMenuItem = nil

        // 0. Update row, only while an update is available, downloading or staged
        if updater.hasUpdate {
            let item = NSMenuItem(title: "", action: #selector(installUpdate), keyEquivalent: "")
            item.target = self
            configureUpdateItem(item, for: updater.status)
            menu.addItem(item)
            menu.addItem(.separator())
            updateMenuItem = item
        }

        // 1. Top Header Row (Airband + status subtitle + native NSSwitch)
        let header = headerView ?? {
            let view = MenuHeaderView()
            view.onToggle = { [weak self] isOn in
                self?.controller.isEnabled = isOn
            }
            headerView = view
            return view
        }()
        let headerItem = NSMenuItem()
        headerItem.view = header
        menu.addItem(headerItem)

        menu.addItem(.separator())

        // 2. Device Row (either selector submenu if >1 headset, or clean status row)
        if controller.headsets.count > 1 {
            deviceRowView = nil
            let pickerItem = NSMenuItem(
                title: controller.selectedHeadset?.name ?? L10n.text("Bluetooth Headset"),
                action: nil,
                keyEquivalent: ""
            )
            pickerItem.subtitle = deviceSubtitle
            if let img = NSImage(systemSymbolName: HeadsetSymbol.name(for: controller.selectedHeadset), accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
                img.isTemplate = true
                pickerItem.image = img
            }
            let sub = NSMenu()
            for device in controller.headsets {
                let item = NSMenuItem(
                    title: device.name,
                    action: #selector(selectHeadset(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = device.outputUID
                item.state = (device.outputUID == controller.selectedHeadset?.outputUID) ? .on : .off
                if device.canUseStereoHFP {
                    item.subtitle = L10n.format("Stereo HFP · %@", device.formattedSampleRate)
                } else if device.isBlockedByHID {
                    item.subtitle = L10n.text("Blocked by BT HID")
                } else {
                    item.subtitle = L10n.text("Unsupported")
                }
                sub.addItem(item)
            }
            pickerItem.submenu = sub
            menu.addItem(pickerItem)
        } else {
            let row = deviceRowView ?? {
                let view = MenuDeviceRowView()
                deviceRowView = view
                return view
            }()
            let deviceItem = NSMenuItem()
            deviceItem.view = row
            menu.addItem(deviceItem)
        }

        // Bluetooth keyboard/mouse blocking Stereo HFP; hidden otherwise
        let hidItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        menu.addItem(hidItem)
        hidWarningMenuItem = hidItem

        // Contextual warning / permission row; hidden when there's nothing to say
        let contextualItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        menu.addItem(contextualItem)
        contextualMenuItem = contextualItem

        menu.addItem(.separator())

        // 3. Mode preset (Balanced / Always Ready / Battery Saver + Idle Pause overrides)
        let modeItem = NSMenuItem(title: L10n.text("Mode"), action: nil, keyEquivalent: "")
        modeItem.subtitle = controller.activePresetLabel
        modeItem.submenu = buildModeSubmenu()
        menu.addItem(modeItem)

        // 4. Instant Mic toggle (native checkmark item)
        let prewarmItem = NSMenuItem(
            title: L10n.text("Instant Mic (<100ms)"),
            action: #selector(togglePrewarmMic),
            keyEquivalent: ""
        )
        prewarmItem.target = self
        menu.addItem(prewarmItem)
        prewarmMenuItem = prewarmItem

        // 5. Options (native cascading submenu — opens smoothly on hover like Tailscale)
        let optionsItem = NSMenuItem(title: L10n.text("Options"), action: nil, keyEquivalent: "")
        optionsItem.submenu = buildOptionsSubmenu()
        menu.addItem(optionsItem)

        menu.addItem(.separator())

        // 6. Quit
        let quitItem = NSMenuItem(title: L10n.text("Quit Airband"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        syncLiveHeaderAndDeviceViews()
    }

    private func buildModeSubmenu() -> NSMenu {
        let sub = NSMenu()
        let active = controller.activePreset
        for preset in AirbandPreset.allCases {
            let item = NSMenuItem(
                title: preset.title,
                action: #selector(selectPreset(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = preset.rawValue
            item.subtitle = preset.menuSubtitle
            item.state = (active == preset) ? .on : .off
            sub.addItem(item)
        }

        sub.addItem(.separator())

        let idleItem = NSMenuItem(title: L10n.text("Idle Pause"), action: nil, keyEquivalent: "")
        idleItem.subtitle = idlePauseSummary
        idleItem.submenu = buildIdlePauseSubmenu()
        sub.addItem(idleItem)
        return sub
    }

    private var idlePauseSummary: String {
        switch controller.idlePauseMode {
        case .off:
            return L10n.text("Never")
        case .userActivity:
            return controller.idleTimeout.label
        case .micActivity:
            return L10n.text("15 min after mic")
        }
    }

    private func buildIdlePauseSubmenu() -> NSMenu {
        let sub = NSMenu()
        for option in IdleTimeoutOption.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(selectIdleTimeout(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = option.rawValue
            let isSelected: Bool
            if option == .never {
                isSelected = controller.idlePauseMode == .off
            } else {
                isSelected = controller.idlePauseMode == .userActivity && controller.idleTimeout == option
            }
            item.state = isSelected ? .on : .off
            sub.addItem(item)
        }

        let micIdle = NSMenuItem(
            title: L10n.text("15 min after mic"),
            action: #selector(selectMicIdleMode),
            keyEquivalent: ""
        )
        micIdle.target = self
        micIdle.state = (controller.idlePauseMode == .micActivity) ? .on : .off
        sub.addItem(micIdle)

        if controller.idlePauseMode != .off {
            sub.addItem(.separator())
            let keepPlaying = NSMenuItem(
                title: L10n.text("Keep Active While Playing"),
                action: #selector(toggleDeferWhilePlaying),
                keyEquivalent: ""
            )
            keepPlaying.target = self
            keepPlaying.state = controller.deferReleaseWhilePlaying ? .on : .off
            sub.addItem(keepPlaying)
        }
        return sub
    }

    private func buildOptionsSubmenu() -> NSMenu {
        let sub = NSMenu()

        let autoEnable = NSMenuItem(
            title: L10n.text("Auto-enable on Connect"),
            action: #selector(toggleAutoEnable),
            keyEquivalent: ""
        )
        autoEnable.target = self
        autoEnable.state = controller.autoEnableOnConnect ? .on : .off
        sub.addItem(autoEnable)

        let sleepPause = NSMenuItem(
            title: L10n.text("Pause on Sleep"),
            action: #selector(toggleSleepPause),
            keyEquivalent: ""
        )
        sleepPause.target = self
        sleepPause.state = controller.pauseOnSleep ? .on : .off
        sub.addItem(sleepPause)

        let lockPause = NSMenuItem(
            title: L10n.text("Pause on Screen Lock"),
            action: #selector(toggleLockPause),
            keyEquivalent: ""
        )
        lockPause.target = self
        lockPause.state = controller.pauseOnScreenLock ? .on : .off
        sub.addItem(lockPause)

        sub.addItem(.separator())

        let showBadge = NSMenuItem(
            title: L10n.text("Show Rate in Menu Bar"),
            action: #selector(toggleShowBadge),
            keyEquivalent: ""
        )
        showBadge.target = self
        showBadge.state = controller.showMenuBarBadge ? .on : .off
        sub.addItem(showBadge)

        let launchAtLogin = NSMenuItem(
            title: L10n.text("Launch at Login"),
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLogin.target = self
        launchAtLogin.state = controller.launchAtLogin ? .on : .off
        sub.addItem(launchAtLogin)

        sub.addItem(.separator())

        let checkItem = NSMenuItem(
            title: L10n.text("Check for Updates…"),
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        checkItem.target = self
        checkItem.isEnabled = updater.isRunning && updater.canCheckForUpdates
        checkItem.subtitle = updateCheckSubtitle
        sub.addItem(checkItem)

        let autoCheck = NSMenuItem(
            title: L10n.text("Check for Updates Automatically"),
            action: #selector(toggleAutoCheckUpdates),
            keyEquivalent: ""
        )
        autoCheck.target = self
        autoCheck.isEnabled = updater.isRunning
        autoCheck.state = updater.checksAutomatically ? .on : .off
        sub.addItem(autoCheck)

        let autoInstall = NSMenuItem(
            title: L10n.text("Install Updates Automatically"),
            action: #selector(toggleAutoInstallUpdates),
            keyEquivalent: ""
        )
        autoInstall.target = self
        autoInstall.isEnabled = updater.isRunning
        autoInstall.state = updater.installsAutomatically ? .on : .off
        sub.addItem(autoInstall)

        sub.addItem(.separator())

        let setupGuide = NSMenuItem(
            title: L10n.text("Setup Guide…"),
            action: #selector(openSetupGuide),
            keyEquivalent: ""
        )
        setupGuide.target = self
        sub.addItem(setupGuide)

        let diagItem = NSMenuItem(title: L10n.text("Diagnostics"), action: nil, keyEquivalent: "")
        diagItem.submenu = buildDiagnosticsSubmenu()
        sub.addItem(diagItem)

        return sub
    }

    private func buildDiagnosticsSubmenu() -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false

        if let d = controller.selectedHeadset {
            var lines = [
                L10n.format("Profile: %@", L10n.text(d.profileLabel)),
                L10n.format("Sample Rate: %@", d.formattedSampleRate),
                "shsp / shal / shen / btfo: \(Self.flagsLine(d))",
                L10n.format("IDs: out %u, in %@", d.outputDeviceID, d.inputDeviceID.map(String.init) ?? "—")
            ]
            if !controller.connectedHIDDevices.isEmpty {
                lines.append(L10n.format("BT HID: %@", controller.connectedHIDDevices.joined(separator: ", ")))
            }
            for line in lines {
                let info = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                info.isEnabled = false
                sub.addItem(info)
            }
            sub.addItem(.separator())
        }

        let versionItem = NSMenuItem(title: "Airband \(Self.appVersion)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        sub.addItem(versionItem)
        sub.addItem(.separator())

        let copyItem = NSMenuItem(
            title: L10n.text("Copy Event Log"),
            action: #selector(copyLog),
            keyEquivalent: ""
        )
        copyItem.target = self
        sub.addItem(copyItem)

        let clearItem = NSMenuItem(
            title: L10n.text("Clear Event Log"),
            action: #selector(clearLog),
            keyEquivalent: ""
        )
        clearItem.target = self
        sub.addItem(clearItem)

        return sub
    }

    private static func flagsLine(_ d: BluetoothHeadsetDevice) -> String {
        let shal = d.stereoHFPAllowed.map { $0 ? "1" : "0" } ?? "—"
        return "\(d.stereoHFPSupported ? 1 : 0) / \(shal) / \(d.stereoHFPEnabled ? 1 : 0) / \(d.formatSettable ? 1 : 0)"
    }

    private func configureHIDWarningItem(_ item: NSMenuItem) {
        item.action = nil
        item.target = nil
        item.isEnabled = false
        guard controller.selectedHeadset?.isBlockedByHID == true else {
            item.title = ""
            item.isHidden = true
            return
        }
        item.isHidden = false
        item.title = L10n.text("Disconnect BT keyboard/mouse for 48 kHz")
    }

    private func configureContextualItem(_ item: NSMenuItem) {
        item.action = nil
        item.target = nil
        item.subtitle = nil
        item.isEnabled = false
        item.isHidden = false

        if case .pendingMicReset = controller.state {
            item.title = L10n.text("Waiting for current mic session to pause…")
        } else if case .pendingAudioPause = controller.state {
            item.title = L10n.text("Pause playback briefly to switch to 48 kHz")
        } else if case .waitingForOtherDevice = controller.state {
            item.title = L10n.text("Switches when AirPods are back on this Mac")
        } else if case .activeLowOrDegraded(let rate) = controller.state, rate > 0 && rate <= 16_000 {
            item.title = L10n.text("Dropped to 16 kHz mono (Bluetooth HID interference)")
        } else if controller.prewarmMic && (controller.micAuthStatus == .denied || controller.micAuthStatus == .restricted) {
            item.title = L10n.text("Open Microphone Privacy Settings…")
            item.action = #selector(openMicPrivacySettings)
            item.target = self
            item.subtitle = L10n.text("Needed for Instant Mic (<100ms)")
            item.isEnabled = true
        } else {
            item.title = ""
            item.isHidden = true
        }
    }

    private func configurePrewarmItem(_ item: NSMenuItem) {
        item.state = controller.prewarmMic ? .on : .off
        item.isEnabled = controller.selectedHeadset?.canUseStereoHFP == true
        item.subtitle = controller.isKeeperHolding ? L10n.text("Link warm") : nil
    }

    private func syncLiveHeaderAndDeviceViews() {
        guard isMenuOpen else { return }
        // A HID-blocked headset can still be armed: it engages once the keyboard/mouse disconnects.
        let canEnable = controller.selectedHeadset.map { $0.canUseStereoHFP || $0.isBlockedByHID } ?? false
        headerView?.configure(
            title: "Airband",
            subtitle: headerSubtitle,
            isOn: controller.isEnabled,
            isEnabled: canEnable,
            isBusy: controller.state.isTransitioning
        )
        let subtitledItems = [prewarmMenuItem, contextualMenuItem].compactMap { $0 }
        let oldSubtitles = subtitledItems.map(\.subtitle)
        if let item = prewarmMenuItem {
            configurePrewarmItem(item)
        }
        if let item = contextualMenuItem {
            configureContextualItem(item)
        }
        if let item = hidWarningMenuItem {
            configureHIDWarningItem(item)
        }
        // With hidden items above it, an open NSMenu re-measures the wrong row when a subtitle
        // changes, so the rows overflow and clip Quit. Re-showing the row makes it measure that row.
        for (item, oldSubtitle) in zip(subtitledItems, oldSubtitles) where item.subtitle != oldSubtitle && !item.isHidden {
            item.isHidden = true
            item.isHidden = false
        }

        if let device = controller.selectedHeadset {
            deviceRowView?.configure(
                deviceName: device.name,
                subtitle: deviceSubtitle,
                symbolName: HeadsetSymbol.name(for: device),
                sampleRate: device.formattedSampleRate,
                isActiveHighStereo: controller.state == .activeHighStereo,
                isDegraded: device.isDegradedMono || device.isBlockedByHID,
                isConnected: true
            )
        } else {
            deviceRowView?.configure(
                deviceName: L10n.text("No AirPods Connected"),
                subtitle: L10n.text("Connect AirPods Pro 2+, 4 or Max 2"),
                symbolName: HeadsetSymbol.name(for: nil),
                sampleRate: nil,
                isActiveHighStereo: false,
                isDegraded: false,
                isConnected: false
            )
        }
    }

    private var headerSubtitle: String {
        switch controller.state {
        case .activeHighStereo:
            return L10n.text("48 kHz High Stereo")
        case .enabling:
            return L10n.text("Switching…")
        case .disabling:
            return L10n.text("Turning Off…")
        case .pendingMicReset:
            return L10n.text("Pending Mic Idle")
        case .pendingAudioPause:
            return L10n.text("Pause audio for 48 kHz")
        case .waitingForOtherDevice:
            return L10n.text("In Use on Another Device")
        case .activeLowOrDegraded(let rate):
            return rate <= 16_000 ? L10n.text("Degraded (Mono)") : L10n.text("24 kHz Low Stereo")
        case .pausedForIdleOrLock(let reason):
            return L10n.format("Paused (%@)", L10n.text(reason))
        case .off:
            return L10n.text("Off")
        case .noSupportedDevice:
            return controller.selectedHeadset == nil ? L10n.text("Disconnected") : L10n.text("Unsupported Headset")
        case .blockedByBluetoothHID:
            return L10n.text("Blocked by Bluetooth HID")
        }
    }

    private var deviceSubtitle: String {
        guard let device = controller.selectedHeadset else { return "" }
        if device.isBlockedByHID {
            let names = controller.connectedHIDDevices
            return names.isEmpty ? L10n.text("Blocked by Bluetooth keyboard/mouse") : L10n.format("Blocked by %@", names.joined(separator: ", "))
        }
        if !device.canUseStereoHFP {
            return L10n.text("Stereo HFP not supported")
        }
        var parts: [String] = []
        if device.isHighStereo {
            parts.append(L10n.text("High Stereo"))
        } else if device.isLowStereo {
            parts.append(L10n.text("Low Stereo"))
        } else if device.isDegradedMono {
            parts.append(L10n.text("Mono"))
        } else if device.isInA2DP {
            parts.append(L10n.text("Normal Audio"))
        } else {
            parts.append(L10n.text("Standard"))
        }
        if device.nominalSampleRate > 0 {
            parts.append(device.formattedSampleRate)
        }
        if controller.isKeeperHolding {
            parts.append(L10n.text("Mic Ready"))
        } else if device.isInputRunning {
            parts.append(L10n.text("Mic Active"))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Updates

    private func configureUpdateItem(_ item: NSMenuItem, for status: UpdateStatus) {
        let version = Self.displayVersion(status.version ?? "")
        switch status {
        case .available, .readyToInstall:
            item.title = L10n.format("Update Available (%@) — Install & Restart", version)
            item.isEnabled = true
        case .downloading(_, let progress):
            let pct = progress.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
            item.title = L10n.format("Downloading Update (%@)…%@", version, pct)
            item.isEnabled = false
        case .installing:
            item.title = L10n.format("Installing Update (%@)…", version)
            item.isEnabled = false
        case .idle, .checking, .upToDate, .failed:
            item.isHidden = true
            return
        }
        item.isHidden = false
        if let img = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium)) {
            img.isTemplate = true
            item.image = img
        }
    }

    private var updateCheckSubtitle: String? {
        guard updater.isRunning else { return L10n.text("Unavailable in this build") }
        switch updater.status {
        case .checking: return L10n.text("Checking…")
        case .upToDate: return L10n.text("Airband is up to date")
        case .failed: return L10n.text("Last check failed")
        default: return nil
        }
    }

    private static func displayVersion(_ v: String) -> String {
        v.hasPrefix("v") ? v : "v\(v)"
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    @objc private func installUpdate() {
        updater.installAndRestart()
    }

    @objc private func checkForUpdates() {
        switch updater.status {
        case .available, .readyToInstall:
            presentManualUpdateAlert(for: updater.status)
            return
        default:
            break
        }
        guard updater.canCheckForUpdates else { return }
        awaitingManualUpdateResult = true
        updater.checkForUpdates()
    }

    private func presentManualUpdateResultIfNeeded(_ status: UpdateStatus) {
        guard awaitingManualUpdateResult else { return }
        switch status {
        case .upToDate, .available, .readyToInstall, .failed:
            awaitingManualUpdateResult = false
            presentManualUpdateAlert(for: status)
        case .idle, .checking, .downloading, .installing:
            break
        }
        scheduleMemoryPressureRelief(after: 0.5)
    }

    private func presentManualUpdateAlert(for status: UpdateStatus) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        switch status {
        case .upToDate:
            alert.alertStyle = .informational
            alert.messageText = L10n.text("Airband is up to date")
            let current = Self.displayVersion(
                Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
            )
            alert.informativeText = L10n.format("Airband %@ is the latest version available.", current)
            alert.addButton(withTitle: L10n.text("OK"))
            alert.runModal()
        case .available(let version), .readyToInstall(let version):
            alert.alertStyle = .informational
            alert.messageText = L10n.text("Update Available")
            alert.informativeText = L10n.format("Airband %@ is available.", Self.displayVersion(version))
            alert.addButton(withTitle: L10n.text("Install & Restart"))
            alert.addButton(withTitle: L10n.text("Later"))
            if alert.runModal() == .alertFirstButtonReturn {
                updater.installAndRestart()
            }
        case .failed(let message):
            alert.alertStyle = .warning
            alert.messageText = L10n.text("Update Check Failed")
            alert.informativeText = message
            alert.addButton(withTitle: L10n.text("OK"))
            alert.runModal()
        case .idle, .checking, .downloading, .installing:
            break
        }
        scheduleMemoryPressureRelief(after: 0.5)
    }

    @objc private func toggleAutoCheckUpdates() {
        updater.checksAutomatically.toggle()
    }

    @objc private func toggleAutoInstallUpdates() {
        updater.installsAutomatically.toggle()
    }

    // MARK: - Actions

    @objc private func selectHeadset(_ sender: NSMenuItem) {
        if let uid = sender.representedObject as? String {
            controller.selectedOutputUID = uid
        }
    }

    @objc private func togglePrewarmMic() {
        controller.prewarmMic.toggle()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let preset = AirbandPreset(rawValue: raw) {
            controller.applyPreset(preset)
        }
    }

    @objc private func selectIdleTimeout(_ sender: NSMenuItem) {
        if let option = IdleTimeoutOption(rawValue: sender.tag) {
            if option == .never {
                controller.idlePauseMode = .off
                controller.idleTimeout = .never
            } else {
                controller.idlePauseMode = .userActivity
                controller.idleTimeout = option
            }
        }
    }

    @objc private func selectMicIdleMode() {
        controller.idlePauseMode = .micActivity
    }

    @objc private func openSetupGuide() {
        onOpenOnboarding?()
    }

    @objc private func toggleDeferWhilePlaying() {
        controller.deferReleaseWhilePlaying.toggle()
    }

    @objc private func toggleAutoEnable() {
        controller.autoEnableOnConnect.toggle()
    }

    @objc private func toggleSleepPause() {
        controller.pauseOnSleep.toggle()
    }

    @objc private func toggleLockPause() {
        controller.pauseOnScreenLock.toggle()
    }

    @objc private func toggleShowBadge() {
        controller.showMenuBarBadge.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        controller.setLaunchAtLogin(!controller.launchAtLogin)
    }

    @objc private func copyLog() {
        controller.copyDiagnosticsLog()
    }

    @objc private func clearLog() {
        controller.clearDiagnosticsLog()
    }

    @objc private func openMicPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        controller.shutdownForTermination()
        NSApp.terminate(nil)
    }
}

// MARK: - Native AppKit Header Row (matches Tailscale top row)

private final class MenuHeaderView: NSView {
    private let titleLabel = NSTextField(labelWithString: "Airband")
    private let subtitleLabel = NSTextField(labelWithString: L10n.text("Off"))
    private let toggleSwitch = MenuSwitch()
    private let spinner = NSProgressIndicator()

    var onToggle: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 44))
        autoresizingMask = [.width]
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // NSMenu's popup window is never key in an accessory app, so NSSwitch draws in inactive gray.
    // Making it key as the view moves in lets the switch use the accent color, without activating the app;
    // resigning when detached avoids leaving AppKit's status bar tracking stuck after close.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            window?.resignKey()
        }
        super.viewWillMove(toWindow: newWindow)
        newWindow?.becomeKey()
    }

    private func setup() {
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        toggleSwitch.controlSize = .regular
        toggleSwitch.setAccessibilityLabel(L10n.text("Enable Airband"))
        toggleSwitch.target = self
        toggleSwitch.action = #selector(switchChanged)
        toggleSwitch.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.setAccessibilityLabel(L10n.text("Switching"))

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(textStack)
        addSubview(spinner)
        addSubview(toggleSwitch)

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: spinner.leadingAnchor, constant: -8),

            spinner.trailingAnchor.constraint(equalTo: toggleSwitch.leadingAnchor, constant: -8),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),

            toggleSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            toggleSwitch.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(title: String, subtitle: String, isOn: Bool, isEnabled: Bool, isBusy: Bool) {
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        toggleSwitch.isEnabled = isEnabled
        let targetState: NSControl.StateValue = isOn ? .on : .off
        if toggleSwitch.state != targetState {
            toggleSwitch.state = targetState
        }
        if isBusy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    @objc private func switchChanged() {
        onToggle?(toggleSwitch.state == .on)
    }
}

/// Takes the first click in the (non-key-at-click-time) menu window instead of swallowing it.
private final class MenuSwitch: NSSwitch {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Native AppKit Device Status Row (matches Tailscale account row)

private final class MenuDeviceRowView: NSView {
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 46))
        autoresizingMask = [.width]
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 15
        iconBadge.translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconBadge.addSubview(iconView)

        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconBadge)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            iconBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            iconBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 30),
            iconBadge.heightAnchor.constraint(equalToConstant: 30),

            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(
        deviceName: String,
        subtitle: String,
        symbolName: String,
        sampleRate: String?,
        isActiveHighStereo: Bool,
        isDegraded: Bool,
        isConnected: Bool
    ) {
        nameLabel.stringValue = deviceName
        nameLabel.textColor = isConnected ? .labelColor : .secondaryLabelColor
        detailLabel.stringValue = subtitle

        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        iconView.image = sym

        if isActiveHighStereo {
            iconBadge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            iconView.contentTintColor = .white
        } else if isDegraded {
            iconBadge.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.22).cgColor
            iconView.contentTintColor = .systemOrange
        } else {
            iconBadge.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            iconView.contentTintColor = .secondaryLabelColor
        }
    }
}

enum MenuBarIcon {
    /// NSStatusBarButton sizes itself from a raw symbol's cap-height alignment rect, which
    /// grows the button past the menu bar and clips the top and bottom of waveform.circle.fill.
    static func fullCanvasTemplate(_ symbol: NSImage) -> NSImage {
        draw(symbol) { _ in }
    }

    /// Returns `symbol` with a small dot in the top-right corner, set off from
    /// the glyph by a transparent ring so it reads at 16pt in light and dark
    /// menu bars. The result is a template image like the input.
    static func withUpdateDot(_ symbol: NSImage, dotDiameter: CGFloat = 5.5, ringWidth: CGFloat = 1.5) -> NSImage {
        draw(symbol) { rect in
            guard let ctx = NSGraphicsContext.current else { return }

            let dot = NSRect(
                x: rect.maxX - dotDiameter,
                y: rect.maxY - dotDiameter,
                width: dotDiameter,
                height: dotDiameter
            )
            ctx.saveGraphicsState()
            ctx.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: -ringWidth, dy: -ringWidth)).fill()
            ctx.restoreGraphicsState()

            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    private static func draw(_ symbol: NSImage, overlay: @escaping (NSRect) -> Void) -> NSImage {
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            overlay(rect)
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// SF Symbol for a headset row: AirPods Max get their own glyph, everything else the AirPods Pro one.
enum HeadsetSymbol {
    static func name(for device: BluetoothHeadsetDevice?) -> String {
        device?.isAirPodsMax == true ? "airpodsmax" : "airpodspro"
    }
}
