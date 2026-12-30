//
//  AppDelegate.swift
//  Awayke
//

import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let powerManager = PowerManager()
    private let helper = HelperManager.shared
    private let displayKeeper = DisplayWakeKeeper()
    private let clamshellKeeper = ClamshellWakeKeeper()
    private let batteryMonitor = BatteryMonitor()
    private let autoOffTimer = AutoOffTimer()
    private let idleSession = IdleSession()
    private let lidMonitor = LidMonitor()
    private let lidSession = LidSessionTracker()
    private var statusInteractionView: StatusItemInteractionView?
    private var appearanceObservation: NSKeyValueObservation?

    private lazy var wakeModeController = WakeModeController(
        assertions: displayKeeper,
        clamshell: clamshellKeeper,
        systemSleep: powerManager
    )
    private lazy var statusInteractionController = StatusItemInteractionController(
        onAction: { [weak self] action in
            self?.handleStatusClick(action)
        },
        onContextMenu: { [weak self] in
            self?.showMenu()
        }
    )
    private let thresholdDefaultsKey = "autoOffThreshold"
    private let thresholdOptions = [0, 10, 20, 30]
    private let durationOptions = [15, 30, 60, 120]
    private let idleOptions = [5, 15, 30]

    /// The user's requested mode, retained while battery auto-off is active.
    private var intentMode = WakeMode.off
    /// Battery auto-off is currently holding Awayke off.
    private var suspendedForBattery = false
    /// The user turned Awayke on while already below the floor. Auto-off
    /// stands down until the machine next reaches AC.
    private var overrideBattery = false
    /// Most recent battery reading, for re-evaluating on threshold change.
    private var lastSnapshot: BatterySnapshot?
    /// A wake-mode transition is outstanding. Guards against overlapping
    /// operations and duplicate admin prompts on the fallback path.
    private var powerChangeInFlight = false
    /// A session can end while a battery-driven pmset change is still in
    /// flight. Remember that event so it is not lost.
    private var pendingSessionEnd: SessionEndReason?

    /// How an active mode ends. Exactly one applies at a time.
    private enum Session: Equatable {
        case indefinite
        case timer(minutes: Int)
        case untilLidReopens
        case untilIdle(minutes: Int)
    }

    private enum SessionEndReason {
        case timer
        case lidReopened
        case idle(minutes: Int)
        case helperLost

        var notificationBody: String {
            switch self {
            case .timer: return "Timer finished."
            case .lidReopened: return "The lid was reopened."
            case .idle(let minutes): return "No activity for \(minutes) minutes."
            case .helperLost: return "Lost the helper that was blocking sleep."
            }
        }
    }

    /// Low-battery floor; 0 disables the feature. Persisted.
    private var threshold: Int {
        get { UserDefaults.standard.integer(forKey: thresholdDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: thresholdDefaultsKey) }
    }

    /// What is actually applied to the system.
    private var effectiveMode: WakeMode { wakeModeController.mode }
    private var effectiveActive: Bool { effectiveMode.isActive }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task { await helper.removeLegacyHelper() }
        helper.register()
        helper.onSleepHoldLost = { [weak self] in self?.endSession(reason: .helperLost) }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "Awayke"
        statusItem = item

        if let button = item.button {
            button.setAccessibilityIdentifier("Awayke")
            button.target = self
            button.action = #selector(handleAccessibleActivation(_:))

            let interactionView = StatusItemInteractionView(
                frame: button.bounds,
                controller: statusInteractionController
            )
            interactionView.autoresizingMask = [.width, .height]
            button.addSubview(interactionView)
            statusInteractionView = interactionView

            // The menu bar can be light or dark independently of the system
            // appearance, so redraw the icon whenever the button's appearance
            // resolves differently.
            appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
                self?.refreshStatusItem()
            }
        }

        refreshStatusItem()

        // Recovery from crash / force-kill: pmset disablesleep is a
        // persistent system setting, so a previous instance that died
        // without running its quit cleanup leaves SleepDisabled = 1.
        // Silently reset it via the helper. Skipped if the helper isn't
        // approved (no password prompt for cleanup the user didn't ask for).
        if helper.isUsable {
            // Clicks wait until the helper is current and the reset is done,
            // so the reset can't undo a turn-on.
            powerChangeInFlight = true
            Task {
                await helper.replaceOutdatedHelper()
                guard helper.isUsable else {
                    powerChangeInFlight = false
                    return
                }
                // The helper only, so this cleanup never asks for a password.
                do {
                    try await helper.setSleepDisabled(false)
                } catch {
                    NSLog("Awayke: couldn't reset the sleep setting: \(error.localizedDescription)")
                }
                powerChangeInFlight = false
            }
        }

        if threshold > 0 {
            requestNotificationAuthorization()
        }

        batteryMonitor.onChange = { [weak self] snapshot in
            self?.handleBattery(snapshot)
        }
        batteryMonitor.start()

        autoOffTimer.onExpire = { [weak self] in self?.handleTimerExpired() }
        // Keeps the tooltip's remaining-time readout live.
        autoOffTimer.onTick = { [weak self] in self?.refreshStatusItem() }

        idleSession.onExpire = { [weak self] minutes in
            self?.endSession(reason: .idle(minutes: minutes))
        }

        lidMonitor.onChange = { [weak self] closed in
            guard let self else { return }
            if self.lidSession.handle(lidClosed: closed) {
                self.endSession(reason: .lidReopened)
            }
        }
        if !lidMonitor.start() {
            NSLog("Awayke: lid monitoring unavailable; until-lid-reopens sessions cannot end on their own.")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Never leave a wake override active. Defer termination until a
        // fallback pmset cleanup finishes, so the main run loop stays alive
        // for any authentication UI the fallback may need to show.
        guard effectiveActive else { return .terminateNow }

        wakeModeController.apply(.off) { _ in
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    @objc private func handleAccessibleActivation(_ sender: NSStatusBarButton) {
        statusInteractionController.receiveAccessibleActivation()
    }

    private func handleStatusClick(_ action: StatusClickAction) {
        setMode(effectiveMode.target(after: action))
    }

    // MARK: - State application

    /// Applies a user-requested mode. Always clears any battery suspension,
    /// because an explicit activation overrides the auto-off machine.
    ///
    /// - Parameter session: How an active mode ends. When nil, switching
    ///   between active modes keeps the running session, and turning on
    ///   starts an indefinite one. Ignored when turning off.
    private func setMode(_ mode: WakeMode, session: Session? = nil) {
        guard !powerChangeInFlight else { return }
        powerChangeInFlight = true
        let shouldKeepSession = session == nil && effectiveActive && mode.isActive

        wakeModeController.apply(mode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.powerChangeInFlight = false
                switch result {
                case .success:
                    self.intentMode = mode
                    self.suspendedForBattery = false
                    // Only an "on" issued while already below the floor
                    // counts as an override. Turning on at a healthy
                    // charge leaves auto-off armed for the discharge.
                    self.overrideBattery = mode.isActive && self.isBelowFloor
                    if !shouldKeepSession {
                        self.cancelSessions()
                        if mode.isActive {
                            self.startSession(session ?? .indefinite)
                        }
                    }
                    self.refreshStatusItem()
                case .failure(let error):
                    self.presentError(error)
                }
                self.processPendingSessionEnd()
            }
        }
    }

    private func startSession(_ session: Session) {
        switch session {
        case .indefinite:
            break
        case .timer(let minutes):
            autoOffTimer.start(minutes: minutes)
        case .untilLidReopens:
            lidSession.start(lidClosed: lidMonitor.isClosed)
        case .untilIdle(let minutes):
            idleSession.start(minutes: minutes)
        }
    }

    private func cancelSessions() {
        autoOffTimer.cancel()
        lidSession.cancel()
        idleSession.cancel()
    }

    /// The running session, or nil while Awayke is not active.
    private var activeSession: Session? {
        guard effectiveActive else { return nil }
        if lidSession.isActive { return .untilLidReopens }
        if let minutes = autoOffTimer.minutes { return .timer(minutes: minutes) }
        if let minutes = idleSession.idleMinutes { return .untilIdle(minutes: minutes) }
        return .indefinite
    }

    /// Latest reading is on battery and under the configured floor.
    private var isBelowFloor: Bool {
        guard threshold > 0, let snapshot = lastSnapshot else { return false }
        return !snapshot.onAC && snapshot.percent < threshold
    }

    /// The countdown ran out. Same end state as a manual "Turn Off".
    private func handleTimerExpired() {
        endSession(reason: .timer)
    }

    /// Ends any kind of bounded session. This is intentionally shared by
    /// timer, lid, and idle sessions so all interact identically with battery
    /// suspension and in-flight helper calls.
    private func endSession(reason: SessionEndReason) {
        cancelSessions()
        guard intentMode.isActive else { return }

        // Battery auto-off already re-enabled sleep, so there is nothing
        // to undo at the system level - just clear the state. Avoids a
        // redundant pmset round-trip (and an admin prompt on the
        // osascript fallback path).
        guard !suspendedForBattery else {
            intentMode = .off
            suspendedForBattery = false
            overrideBattery = false
            refreshStatusItem()
            notify(title: "Awayke turned off", body: reason.notificationBody)
            return
        }

        guard !powerChangeInFlight else {
            pendingSessionEnd = reason
            return
        }
        powerChangeInFlight = true

        wakeModeController.apply(.off) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.powerChangeInFlight = false
                switch result {
                case .success:
                    self.intentMode = .off
                    self.overrideBattery = false
                    self.refreshStatusItem()
                    self.notify(title: "Awayke turned off", body: reason.notificationBody)
                    // The Mac can now sleep against the user's wish, so this
                    // one is not left to a notification they may not allow.
                    if case .helperLost = reason {
                        self.presentError(HelperError.sleepHoldLost)
                    }
                case .failure(let error):
                    // Do not claim the session ended if the active wake
                    // mechanism could not be restored. The icon remains
                    // active and the error makes the failed safety action
                    // visible to the user.
                    //
                    // LidSessionTracker.handle already cleared itself when it
                    // reported the reopen, so without this the session is gone
                    // and nothing can ever end it. Re-arm so the next
                    // close/open cycle retries. A timer deadline has genuinely
                    // passed and has no duration to restore, so it does not
                    // re-arm. Neither does an idle session: the user is still
                    // idle, so it would fail again on the next check.
                    if case .lidReopened = reason {
                        self.lidSession.start(lidClosed: self.lidMonitor.isClosed)
                    }
                    self.refreshStatusItem()
                    if case .helperLost = reason {
                        self.presentError(HelperError.sleepHoldUncleared(error))
                    } else {
                        self.presentError(error)
                    }
                }
            }
        }
    }

    private func processPendingSessionEnd() {
        guard !powerChangeInFlight, let reason = pendingSessionEnd else { return }
        pendingSessionEnd = nil
        endSession(reason: reason)
    }

    private func handleBattery(_ snapshot: BatterySnapshot) {
        lastSnapshot = snapshot
        overrideBattery = AutoOffPolicy.shouldKeepOverride(overrideBattery, onAC: snapshot.onAC)

        let action = AutoOffPolicy.decide(
            intent: intentMode.isActive,
            suspended: suspendedForBattery,
            overridden: overrideBattery,
            percent: snapshot.percent,
            onAC: snapshot.onAC,
            threshold: threshold
        )
        guard action != .none else { return }

        // Power notifications arrive faster than a wake-mode transition
        // completes. Drop this one - the in-flight completion
        // re-evaluates against the newest reading.
        guard !powerChangeInFlight else { return }
        powerChangeInFlight = true

        let suspending = (action == .suspend)
        let targetMode = suspending ? WakeMode.off : intentMode
        wakeModeController.apply(targetMode) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.powerChangeInFlight = false
                guard case .success = result else {
                    self.processPendingSessionEnd()
                    return
                }

                self.suspendedForBattery = suspending
                self.refreshStatusItem()
                if suspending {
                    self.notify(title: "Awayke turned off",
                                body: "Battery dropped below \(self.threshold)%.")
                } else {
                    self.notify(title: "Awayke back on",
                                body: "Charging - sleep prevention resumed.")
                }

                self.processPendingSessionEnd()

                // State moved on; re-check against anything that arrived
                // while we were waiting. Terminates because each pass
                // flips `suspendedForBattery`.
                if let latest = self.lastSnapshot {
                    self.handleBattery(latest)
                }
            }
        }
    }

    // MARK: - Menu

    private func showMenu() {
        let menu = NSMenu()

        let stateTitle: String
        if suspendedForBattery {
            stateTitle = "Paused (low battery)"
        } else if effectiveActive, lidSession.isActive {
            stateTitle = lidSession.isWaitingForClose
                ? "\(modeTitle) - waiting for lid to close"
                : "\(modeTitle) - until lid reopens"
        } else if effectiveActive, let remaining = autoOffTimer.remaining {
            stateTitle = "\(modeTitle) - \(formatRemaining(remaining)) left"
        } else if effectiveActive, let minutes = idleSession.idleMinutes {
            stateTitle = "\(modeTitle) - until idle \(formatRemaining(TimeInterval(minutes) * 60))"
        } else {
            stateTitle = modeTitle
        }
        let stateItem = NSMenuItem(title: stateTitle, action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        menu.addItem(.separator())

        menu.addItem(keepAwakeSubmenuItem())
        menu.addItem(autoOffSubmenuItem())

        if let helperRow = helperStatusMenuItem() {
            menu.addItem(.separator())
            menu.addItem(helperRow)
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Uninstall Awayke…", action: #selector(menuUninstall), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Awayke", action: #selector(menuQuit), keyEquivalent: "q"))

        for item in menu.items where item.action != nil {
            item.target = self
        }
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    private var modeTitle: String {
        switch effectiveMode {
        case .off:
            return "Off"
        case .displayCanSleep:
            return "On, screen can sleep"
        case .displayAwake:
            return "On, screen stays awake"
        }
    }

    private func keepAwakeSubmenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Keep awayke", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let active = activeSession

        // Tag 0 means "no countdown" - on until turned off.
        let indefinite = NSMenuItem(title: "Indefinitely",
                                    action: #selector(menuKeepAwakeFor(_:)), keyEquivalent: "")
        indefinite.target = self
        indefinite.tag = 0
        indefinite.state = (active == .indefinite) ? .on : .off
        submenu.addItem(indefinite)

        let lidSessionItem = NSMenuItem(
            title: "Until lid is reopened",
            action: #selector(menuKeepAwakeUntilLidReopens),
            keyEquivalent: ""
        )
        lidSessionItem.target = self
        lidSessionItem.state = (active == .untilLidReopens) ? .on : .off
        submenu.addItem(lidSessionItem)

        submenu.addItem(.separator())

        submenu.addItem(presetSubmenuItem(
            title: "Set timer for",
            options: durationOptions,
            action: #selector(menuKeepAwakeFor(_:)),
            active: active,
            session: { .timer(minutes: $0) }
        ))
        submenu.addItem(presetSubmenuItem(
            title: "Until idle for",
            options: idleOptions,
            action: #selector(menuKeepAwakeUntilIdle(_:)),
            active: active,
            session: { .untilIdle(minutes: $0) }
        ))

        parent.submenu = submenu
        return parent
    }

    /// A nested list of minute presets. The running preset and its parent
    /// are both checked, so the kind of session shows without opening it.
    private func presetSubmenuItem(title: String,
                                   options: [Int],
                                   action: Selector,
                                   active: Session?,
                                   session: (Int) -> Session) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for value in options {
            let item = NSMenuItem(title: durationLabel(value), action: action, keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = (active == session(value)) ? .on : .off
            if item.state == .on {
                parent.state = .on
            }
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    private func durationLabel(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) minutes" }
        let hours = minutes / 60
        let rest = minutes % 60
        let hourPart = hours == 1 ? "1 hour" : "\(hours) hours"
        return rest == 0 ? hourPart : "\(hourPart) \(rest) min"
    }

    /// Rounded up to the next whole minute, so a live countdown never
    /// reads "0m" while Awayke is still on.
    private func formatRemaining(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m"
    }

    private func autoOffSubmenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Auto-off on low battery", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let current = threshold
        for value in thresholdOptions {
            let label = value == 0 ? "Off" : "At \(value)%"
            let item = NSMenuItem(title: label, action: #selector(menuSetThreshold(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = (value == current) ? .on : .off
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    private func helperStatusMenuItem() -> NSMenuItem? {
        switch helper.state {
        case .enabled:
            return nil
        case .awaitingApproval:
            return NSMenuItem(title: "Approve helper in System Settings…", action: #selector(menuApproveHelper), keyEquivalent: "")
        case .notRegistered:
            let item = NSMenuItem(title: "Installing helper…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case .notFound:
            let item = NSMenuItem(title: "Helper not found (using fallback)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
    }

    @objc private func menuKeepAwakeFor(_ sender: NSMenuItem) {
        let minutes = sender.tag
        if minutes > 0 {
            requestNotificationAuthorization()
        }
        setMode(intentMode.modeForNewSession, session: minutes > 0 ? .timer(minutes: minutes) : .indefinite)
    }

    @objc private func menuKeepAwakeUntilLidReopens() {
        requestNotificationAuthorization()
        setMode(intentMode.modeForNewSession, session: .untilLidReopens)
    }

    @objc private func menuKeepAwakeUntilIdle(_ sender: NSMenuItem) {
        requestNotificationAuthorization()
        setMode(intentMode.modeForNewSession, session: .untilIdle(minutes: sender.tag))
    }

    @objc private func menuSetThreshold(_ sender: NSMenuItem) {
        threshold = sender.tag
        if threshold > 0 {
            requestNotificationAuthorization()
        }
        // Re-evaluate against the latest reading so a newly-set threshold
        // that is already breached suspends immediately.
        if let snapshot = lastSnapshot {
            handleBattery(snapshot)
        }
    }

    @objc private func menuApproveHelper() { helper.revealInSystemSettings() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    @objc private func menuUninstall() {
        let alert = NSAlert()
        alert.messageText = "Uninstall Awayke?"
        alert.informativeText = "This will remove Awayke's background helper from System Settings and quit the app. You can then move Awayke.app to the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // Sleep is restored while the helper is still there to do it.
        wakeModeController.apply(.off) { [weak self] _ in
            DispatchQueue.main.async {
                self?.helper.unregister()
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - Notifications

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Status item rendering

    private func refreshStatusItem() {
        guard let statusItem, let button = statusItem.button else { return }
        let image = StatusIconRenderer.image(for: effectiveMode, appearance: button.effectiveAppearance)
        statusItem.length = image.size.width
        button.image = image
        button.contentTintColor = nil
        button.title = ""
        button.toolTip = statusToolTip
        statusInteractionView?.toolTip = button.toolTip
    }

    private var statusToolTip: String {
        if suspendedForBattery {
            return "Awayke paused - battery below \(threshold)%. Plug in to resume."
        }
        switch effectiveMode {
        case .off:
            return "Awayke is off. Single-click to keep the Mac awake; double-click to keep the screen awake too."
        case .displayCanSleep:
            return "Awayke is on, screen can sleep. \(sessionToolTip)Single-click to turn off; double-click to keep the screen awake too."
        case .displayAwake:
            return "Awayke is on, screen stays awake. \(sessionToolTip)Single-click to turn off; double-click to let the screen sleep."
        }
    }

    /// How the running session ends, with a trailing space, or empty when it
    /// is indefinite.
    private var sessionToolTip: String {
        if lidSession.isActive {
            return lidSession.isWaitingForClose
                ? "Turns off after the lid is closed and reopened. "
                : "Turns off when the lid is reopened. "
        }
        if let remaining = autoOffTimer.remaining {
            return "Turns off in \(formatRemaining(remaining)). "
        }
        if let minutes = idleSession.idleMinutes {
            return "Turns off after \(minutes) minutes without keyboard or mouse input. "
        }
        return ""
    }

    private func presentError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Awayke couldn't toggle sleep."
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
