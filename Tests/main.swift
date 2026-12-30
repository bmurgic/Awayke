import AppKit
import Foundation
import IOKit.pwr_mgt

var failures = 0

func check(_ actual: AutoOffAction, _ expected: AutoOffAction, _ name: String) {
    if actual == expected {
        print("ok - \(name)")
    } else {
        failures += 1
        print("FAIL - \(name): got \(actual), expected \(expected)")
    }
}

// threshold 0 disables the feature entirely
check(AutoOffPolicy.decide(intent: true, suspended: false, percent: 5, onAC: false, threshold: 0),
      .none, "threshold 0 disables")

// suspend just below threshold, on battery
check(AutoOffPolicy.decide(intent: true, suspended: false, percent: 19, onAC: false, threshold: 20),
      .suspend, "suspend below threshold on battery")

// no suspend exactly at threshold (strict less-than)
check(AutoOffPolicy.decide(intent: true, suspended: false, percent: 20, onAC: false, threshold: 20),
      .none, "no suspend at exactly threshold")

// never suspend on AC
check(AutoOffPolicy.decide(intent: true, suspended: false, percent: 5, onAC: true, threshold: 20),
      .none, "no suspend on AC")

// never suspend when the user hasn't turned Awayke on
check(AutoOffPolicy.decide(intent: false, suspended: false, percent: 5, onAC: false, threshold: 20),
      .none, "no suspend when intent off")

// resume at threshold + hysteresis, on AC
check(AutoOffPolicy.decide(intent: true, suspended: true, percent: 25, onAC: true, threshold: 20),
      .resume, "resume at threshold+hysteresis on AC")

// no resume below hysteresis band
check(AutoOffPolicy.decide(intent: true, suspended: true, percent: 24, onAC: true, threshold: 20),
      .none, "no resume below hysteresis")

// resume requires AC even when charge is high
check(AutoOffPolicy.decide(intent: true, suspended: true, percent: 30, onAC: false, threshold: 20),
      .none, "no resume on battery")

// a manual override suppresses suspend for the rest of the discharge
check(AutoOffPolicy.decide(intent: true, suspended: false, overridden: true, percent: 5, onAC: false, threshold: 20),
      .none, "override suppresses suspend")

// the override does not block a later resume once back on AC
check(AutoOffPolicy.decide(intent: true, suspended: true, overridden: true, percent: 25, onAC: true, threshold: 20),
      .resume, "override does not block resume")

func checkBool(_ actual: Bool, _ expected: Bool, _ name: String) {
    if actual == expected {
        print("ok - \(name)")
    } else {
        failures += 1
        print("FAIL - \(name): got \(actual), expected \(expected)")
    }
}

// the override survives while still discharging
checkBool(AutoOffPolicy.shouldKeepOverride(true, onAC: false), true, "override survives on battery")

// reaching AC ends the override, re-arming auto-off for the next discharge
checkBool(AutoOffPolicy.shouldKeepOverride(true, onAC: true), false, "override ends on AC")

// nothing to keep when there was no override
checkBool(AutoOffPolicy.shouldKeepOverride(false, onAC: false), false, "no override stays no override")

var nextAssertionID: IOPMAssertionID = 1
var assertionReleaseAttempts: [IOPMAssertionID] = []
var shouldFailDisplayRelease = true
let releaseFailureKeeper = DisplayWakeKeeper(
    createAssertion: { _, _, _, assertionID in
        assertionID.pointee = nextAssertionID
        nextAssertionID += 1
        return kIOReturnSuccess
    },
    releaseAssertion: { assertionID in
        assertionReleaseAttempts.append(assertionID)
        if assertionID == 2, shouldFailDisplayRelease {
            return kIOReturnError
        }
        return kIOReturnSuccess
    }
)
_ = releaseFailureKeeper.prevent(shouldKeepDisplayAwake: true)
var displayReleaseFailureReported = false
if case .failure = releaseFailureKeeper.updateDisplayAssertion(
    shouldKeepDisplayAwake: false
) {
    displayReleaseFailureReported = true
}
checkBool(displayReleaseFailureReported, true,
          "display assertion release failure is reported")
shouldFailDisplayRelease = false
_ = releaseFailureKeeper.updateDisplayAssertion(
    shouldKeepDisplayAwake: false
)
checkBool(assertionReleaseAttempts.filter { $0 == 2 }.count == 2, true,
          "failed display assertion release remains retryable")

// A lid session started while open waits for a close, then expires on open.
let openStart = LidSessionTracker()
openStart.start(lidClosed: false)
checkBool(openStart.isWaitingForClose, true, "open-start lid session waits for close")
checkBool(openStart.handle(lidClosed: false), false, "open state does not immediately expire")
checkBool(openStart.handle(lidClosed: true), false, "lid close arms session end")
checkBool(openStart.isWaitingForClose, false, "closed session now waits for open")
checkBool(openStart.handle(lidClosed: false), true, "lid reopen expires session")
checkBool(openStart.handle(lidClosed: false), false, "lid session expires only once")

// Starting while already closed (for example through an external display)
// should expire on the next open without requiring another close first.
let closedStart = LidSessionTracker()
closedStart.start(lidClosed: true)
checkBool(closedStart.handle(lidClosed: false), true, "closed-start session expires on open")

let cancelled = LidSessionTracker()
cancelled.start(lidClosed: false)
cancelled.cancel()
checkBool(cancelled.handle(lidClosed: true), false, "cancelled lid session ignores close")
checkBool(cancelled.handle(lidClosed: false), false, "cancelled lid session ignores open")

// If IOKit has not produced its initial reading yet, conservatively wait for
// a complete close/open cycle rather than treating the current state as closed.
let unknownStart = LidSessionTracker()
unknownStart.start(lidClosed: nil)
checkBool(unknownStart.isWaitingForClose, true, "unknown-start session waits for close")
checkBool(unknownStart.handle(lidClosed: true), false, "unknown-start close arms session end")
checkBool(unknownStart.handle(lidClosed: false), true, "unknown-start reopen expires session")

// An idle session expires once the system reports N minutes without input.
var fakeIdleSeconds: TimeInterval = 0
var idleExpiries = 0
let idle = IdleSession(idleSeconds: { fakeIdleSeconds })
var expiredMinutes: Int?
idle.onExpire = { minutes in
    idleExpiries += 1
    expiredMinutes = minutes
}
idle.start(minutes: 15)
checkBool(idle.isActive, true, "started idle session is active")
checkBool(idle.idleMinutes == 15, true, "idle session reports its length")
fakeIdleSeconds = 15 * 60 - 1
idle.check()
checkBool(idleExpiries == 0, true, "idle session does not expire below its length")
fakeIdleSeconds = 15 * 60
idle.check()
checkBool(idleExpiries == 1, true, "idle session expires at its length")
checkBool(expiredMinutes == 15, true, "idle expiry reports the session length")
checkBool(idle.isActive, false, "expired idle session is inactive")
idle.check()
checkBool(idleExpiries == 1, true, "idle session expires only once")

// New input lowers the reported idle time, which restarts the wait.
let resetIdle = IdleSession(idleSeconds: { fakeIdleSeconds })
var resetExpiries = 0
resetIdle.onExpire = { _ in resetExpiries += 1 }
resetIdle.start(minutes: 5)
fakeIdleSeconds = 4 * 60
resetIdle.check()
fakeIdleSeconds = 10
resetIdle.check()
fakeIdleSeconds = 4 * 60
resetIdle.check()
checkBool(resetExpiries == 0, true, "input resets the idle wait")
resetIdle.cancel()

let cancelledIdle = IdleSession(idleSeconds: { fakeIdleSeconds })
var cancelledExpiries = 0
cancelledIdle.onExpire = { _ in cancelledExpiries += 1 }
cancelledIdle.start(minutes: 5)
cancelledIdle.cancel()
fakeIdleSeconds = 60 * 60
cancelledIdle.check()
checkBool(cancelledExpiries == 0, true, "cancelled idle session does not expire")
checkBool(cancelledIdle.idleMinutes == nil, true, "cancelled idle session clears its length")

// Restarting with a new length replaces the old one.
let restartedIdle = IdleSession(idleSeconds: { fakeIdleSeconds })
var restartedExpiries = 0
restartedIdle.onExpire = { _ in restartedExpiries += 1 }
restartedIdle.start(minutes: 5)
restartedIdle.start(minutes: 30)
fakeIdleSeconds = 10 * 60
restartedIdle.check()
checkBool(restartedExpiries == 0, true, "restarted idle session uses the new length")
checkBool(restartedIdle.idleMinutes == 30, true, "restarted idle session reports the new length")
restartedIdle.cancel()

// The timer remembers its length so the menu can check the running preset.
let presetTimer = AutoOffTimer()
presetTimer.start(minutes: 30)
checkBool(presetTimer.minutes == 30, true, "running timer reports its length")
presetTimer.cancel()
checkBool(presetTimer.minutes == nil, true, "cancelled timer clears its length")

func checkWakeMode(_ actual: WakeMode, _ expected: WakeMode, _ name: String) {
    if actual == expected {
        print("ok - \(name)")
    } else {
        failures += 1
        print("FAIL - \(name): got \(actual), expected \(expected)")
    }
}

checkWakeMode(WakeMode.off.target(after: .singleClick), .displayCanSleep,
              "single click turns on and lets the display sleep")
checkWakeMode(WakeMode.displayCanSleep.target(after: .singleClick), .off,
              "single click turns display-can-sleep mode off")
checkWakeMode(WakeMode.displayAwake.target(after: .singleClick), .off,
              "single click turns display-awake mode off")
checkWakeMode(WakeMode.off.target(after: .doubleClick), .displayAwake,
              "double click turns on and keeps the display awake")
checkWakeMode(WakeMode.displayCanSleep.target(after: .doubleClick), .displayAwake,
              "double click switches to display-awake mode")
checkWakeMode(WakeMode.displayAwake.target(after: .doubleClick), .displayCanSleep,
              "double click switches back to display-can-sleep mode")

checkWakeMode(WakeMode.off.modeForNewSession, .displayCanSleep,
              "menu session started while off lets the display sleep")
checkWakeMode(WakeMode.displayCanSleep.modeForNewSession, .displayCanSleep,
              "menu session keeps display-can-sleep mode")
checkWakeMode(WakeMode.displayAwake.modeForNewSession, .displayAwake,
              "menu session keeps display-awake mode")

final class ManualClickScheduler {
    private(set) var delay: TimeInterval?
    private(set) var isCancelled = false
    private var action: (() -> Void)?

    func schedule(after delay: TimeInterval,
                  action: @escaping () -> Void) -> ScheduledClick {
        self.delay = delay
        self.action = action
        isCancelled = false
        return ScheduledClick { [weak self] in
            self?.isCancelled = true
        }
    }

    func fire() {
        guard !isCancelled else { return }
        let pendingAction = action
        action = nil
        pendingAction?()
    }
}

let singleClickScheduler = ManualClickScheduler()
let singleClickResolver = StatusClickResolver(
    systemDoubleClickInterval: 0.25,
    schedule: singleClickScheduler.schedule
)
var singleClickActions: [StatusClickAction] = []
singleClickResolver.receive(clickCount: 1) { singleClickActions.append($0) }
checkBool(singleClickActions.isEmpty, true,
          "single click waits for double-click interval")
checkBool(singleClickScheduler.delay == 0.25, true,
          "single click uses configured interval")
singleClickScheduler.fire()
checkBool(singleClickActions == [.singleClick], true,
          "single click resolves after delay")

let zeroIntervalScheduler = ManualClickScheduler()
let zeroIntervalResolver = StatusClickResolver(
    systemDoubleClickInterval: 0,
    schedule: zeroIntervalScheduler.schedule
)
zeroIntervalResolver.receive(clickCount: 1) { _ in }
checkBool(zeroIntervalScheduler.delay == 0.5, true,
          "zero system interval uses safe fallback")

let doubleClickScheduler = ManualClickScheduler()
let doubleClickResolver = StatusClickResolver(
    systemDoubleClickInterval: 0.25,
    schedule: doubleClickScheduler.schedule
)
var doubleClickActions: [StatusClickAction] = []
doubleClickResolver.receive(clickCount: 1) { doubleClickActions.append($0) }
doubleClickResolver.receive(clickCount: 2) { doubleClickActions.append($0) }
checkBool(doubleClickScheduler.isCancelled, true,
          "double click cancels pending single click")
checkBool(doubleClickActions == [.doubleClick], true,
          "double click resolves once")
doubleClickScheduler.fire()
checkBool(doubleClickActions == [.doubleClick], true,
          "cancelled single click stays cancelled")
doubleClickResolver.receive(clickCount: 3) { doubleClickActions.append($0) }
checkBool(doubleClickActions == [.doubleClick], true,
          "third click does not repeat double click")

let repeatedSingleScheduler = ManualClickScheduler()
let repeatedSingleResolver = StatusClickResolver(
    systemDoubleClickInterval: 0.25,
    schedule: repeatedSingleScheduler.schedule
)
var repeatedSingleActions: [StatusClickAction] = []
repeatedSingleResolver.receive(clickCount: 1) {
    repeatedSingleActions.append($0)
}
repeatedSingleResolver.receive(clickCount: 1) {
    repeatedSingleActions.append($0)
}
checkBool(repeatedSingleScheduler.isCancelled, true,
          "second count-one click cancels pending single click")
checkBool(repeatedSingleActions == [.doubleClick], true,
          "two count-one clicks resolve as double click")

let rightClickScheduler = ManualClickScheduler()
var rightClickActions: [StatusClickAction] = []
var contextMenuCount = 0
let rightClickController = StatusItemInteractionController(
    resolver: StatusClickResolver(
        systemDoubleClickInterval: 0.25,
        schedule: rightClickScheduler.schedule
    ),
    onAction: { rightClickActions.append($0) },
    onContextMenu: { contextMenuCount += 1 }
)
rightClickController.receiveLeftClick(count: 1)
rightClickController.receiveRightClick()
rightClickScheduler.fire()
checkBool(rightClickScheduler.isCancelled, true,
          "right click cancels pending single click")
checkBool(rightClickActions.isEmpty, true,
          "right click prevents pending mode change")
checkBool(contextMenuCount == 1, true,
          "right click opens context menu once")

let accessibleScheduler = ManualClickScheduler()
var accessibleActions: [StatusClickAction] = []
let accessibleController = StatusItemInteractionController(
    resolver: StatusClickResolver(
        systemDoubleClickInterval: 0.25,
        schedule: accessibleScheduler.schedule
    ),
    onAction: { accessibleActions.append($0) },
    onContextMenu: {}
)
accessibleController.receiveLeftClick(count: 1)
accessibleController.receiveAccessibleActivation()
accessibleScheduler.fire()
checkBool(accessibleScheduler.isCancelled, true,
          "accessible activation cancels pending mouse click")
checkBool(accessibleActions == [.singleClick], true,
          "accessible activation resolves single click immediately")

enum TestWakeError: Error {
    case failed
}

final class FakeWakeAssertions: WakeAssertionControlling {
    var preventResult: Result<Void, Error> = .success(())
    var updateDisplayResult: Result<Void, Error> = .success(())
    private(set) var preventCount = 0
    private(set) var allowCount = 0
    private(set) var isPreventingSystemIdleSleep = false
    private(set) var isKeepingDisplayAwake = false

    func prevent(shouldKeepDisplayAwake: Bool) -> Result<Void, Error> {
        preventCount += 1
        if case .success = preventResult {
            isPreventingSystemIdleSleep = true
            isKeepingDisplayAwake = shouldKeepDisplayAwake
        }
        return preventResult
    }

    func updateDisplayAssertion(
        shouldKeepDisplayAwake: Bool
    ) -> Result<Void, Error> {
        guard case .success = updateDisplayResult else {
            return updateDisplayResult
        }
        isKeepingDisplayAwake = shouldKeepDisplayAwake
        return .success(())
    }

    func allow() {
        allowCount += 1
        isPreventingSystemIdleSleep = false
        isKeepingDisplayAwake = false
    }
}

final class FakeClamshellSleep: ClamshellSleepControlling {
    var preventResult: Result<Void, Error> = .success(())
    var allowResult: Result<Void, Error> = .success(())
    private(set) var preventCount = 0
    private(set) var allowCount = 0
    private(set) var reevaluateCount = 0

    func prevent() -> Result<Void, Error> {
        preventCount += 1
        return preventResult
    }

    func allow() -> Result<Void, Error> {
        allowCount += 1
        return allowResult
    }

    func reevaluateLid(completion: @escaping () -> Void) {
        reevaluateCount += 1
        completion()
    }
}

final class FakeSleepFallback: SystemSleepControlling {
    var canDisableSleepSilently = false
    var enableResult: Result<Void, Error> = .success(())
    var disableResult: Result<Void, Error> = .success(())
    private(set) var calls: [Bool] = []

    func disableSleep(_ disable: Bool,
                      completion: @escaping (Result<Void, Error>) -> Void) {
        calls.append(disable)
        completion(disable ? enableResult : disableResult)
    }
}

func makeWakeController(
    assertions: FakeWakeAssertions = FakeWakeAssertions(),
    clamshell: FakeClamshellSleep = FakeClamshellSleep(),
    fallback: FakeSleepFallback = FakeSleepFallback()
) -> (WakeModeController, FakeWakeAssertions, FakeClamshellSleep, FakeSleepFallback) {
    let controller = WakeModeController(
        assertions: assertions,
        clamshell: clamshell,
        systemSleep: fallback
    )
    return (controller, assertions, clamshell, fallback)
}

let displaySleepMode = makeWakeController()
displaySleepMode.0.apply(.displayCanSleep) { _ in }
checkWakeMode(displaySleepMode.0.mode, .displayCanSleep, "display-can-sleep activation updates mode")
checkBool(displaySleepMode.1.isPreventingSystemIdleSleep, true,
          "display-can-sleep mode prevents system idle sleep")
checkBool(displaySleepMode.1.isKeepingDisplayAwake, false,
          "display-can-sleep mode lets the display sleep")
checkBool(displaySleepMode.2.preventCount == 1, true,
          "display-can-sleep mode prevents lid-close sleep")
displaySleepMode.0.apply(.off) { _ in }
checkBool(displaySleepMode.1.isPreventingSystemIdleSleep, false,
          "display-can-sleep shutdown releases assertions")
checkBool(displaySleepMode.2.allowCount == 1, true,
          "display-can-sleep shutdown restores lid-close sleep")

let displayAwakeMode = makeWakeController()
displayAwakeMode.0.apply(.displayAwake) { _ in }
checkWakeMode(displayAwakeMode.0.mode, .displayAwake, "primary clamshell activation updates mode")
checkBool(displayAwakeMode.1.preventCount == 1, true, "display-awake activation starts assertions")
checkBool(displayAwakeMode.1.isKeepingDisplayAwake, true,
          "display-awake mode keeps the display awake")
checkBool(displayAwakeMode.2.preventCount == 1, true, "display-awake activation applies selector")
checkBool(displayAwakeMode.3.calls.isEmpty, true, "working selector skips fallback")
displayAwakeMode.0.apply(.off) { _ in }
checkWakeMode(displayAwakeMode.0.mode, .off, "turning off clears primary clamshell mode")
checkBool(displayAwakeMode.1.allowCount == 1, true, "turning off releases assertions")
checkBool(displayAwakeMode.2.allowCount == 1, true, "turning off restores clamshell sleep")

let failedRestoreClamshell = FakeClamshellSleep()
let failedRestoreMode = makeWakeController(clamshell: failedRestoreClamshell)
failedRestoreMode.0.apply(.displayAwake) { _ in }
failedRestoreClamshell.allowResult = .failure(TestWakeError.failed)
var restoreFailureReported = false
failedRestoreMode.0.apply(.off) { result in
    if case .failure = result { restoreFailureReported = true }
}
checkBool(restoreFailureReported, true, "failed clamshell restore is reported")
checkWakeMode(failedRestoreMode.0.mode, .displayAwake, "failed clamshell restore stays active")
checkBool(failedRestoreMode.1.allowCount == 0, true, "failed clamshell restore keeps assertions")

let fallbackClamshell = FakeClamshellSleep()
fallbackClamshell.preventResult = .failure(TestWakeError.failed)
let fallbackClosedMode = makeWakeController(clamshell: fallbackClamshell)
fallbackClosedMode.0.apply(.displayAwake) { _ in }
checkWakeMode(fallbackClosedMode.0.mode, .displayAwake, "fallback can activate display-awake mode")
checkBool(fallbackClosedMode.3.calls == [true], true, "selector failure enables fallback")
fallbackClosedMode.0.apply(.off) { _ in }
checkBool(fallbackClosedMode.3.calls == [true, false], true, "turning off disables fallback")
checkBool(fallbackClosedMode.1.allowCount == 1, true, "fallback shutdown releases assertions")
checkBool(fallbackClosedMode.2.allowCount == 1, true, "fallback shutdown does not retry selector restore")

let fallbackSwitchClamshell = FakeClamshellSleep()
fallbackSwitchClamshell.preventResult = .failure(TestWakeError.failed)
let fallbackSwitchMode = makeWakeController(clamshell: fallbackSwitchClamshell)
fallbackSwitchMode.0.apply(.displayAwake) { _ in }
fallbackSwitchMode.0.apply(.displayCanSleep) { _ in }
checkWakeMode(fallbackSwitchMode.0.mode, .displayCanSleep, "mode switch works on the fallback")
checkBool(fallbackSwitchMode.3.calls == [true], true, "mode switch keeps the fallback on")
fallbackSwitchMode.0.apply(.off) { _ in }
checkBool(fallbackSwitchMode.3.calls == [true, false], true,
          "turning off after a mode switch disables the fallback")

let failedAssertions = FakeWakeAssertions()
failedAssertions.preventResult = .failure(TestWakeError.failed)
let failedAssertionMode = makeWakeController(assertions: failedAssertions)
var assertionFailureReported = false
failedAssertionMode.0.apply(.displayCanSleep) { result in
    if case .failure = result { assertionFailureReported = true }
}
checkBool(assertionFailureReported, true, "assertion activation failure is reported")
checkWakeMode(failedAssertionMode.0.mode, .off, "failed assertion activation stays off")

let failedClamshell = FakeClamshellSleep()
failedClamshell.preventResult = .failure(TestWakeError.failed)
let failedFallback = FakeSleepFallback()
failedFallback.enableResult = .failure(TestWakeError.failed)
let failedClosedMode = makeWakeController(
    clamshell: failedClamshell,
    fallback: failedFallback
)
var closedFailureReported = false
failedClosedMode.0.apply(.displayAwake) { result in
    if case .failure = result { closedFailureReported = true }
}
checkBool(closedFailureReported, true, "clamshell activation failure is reported")
checkWakeMode(failedClosedMode.0.mode, .off, "failed display-awake activation stays off")
checkBool(failedClosedMode.1.allowCount == 1, true, "failed display-awake activation rolls back assertions")
checkBool(failedClosedMode.2.allowCount == 1, true, "failed display-awake activation restores selector")

let switchMode = makeWakeController()
switchMode.0.apply(.displayCanSleep) { _ in }
switchMode.0.apply(.displayAwake) { _ in }
checkWakeMode(switchMode.0.mode, .displayAwake, "switching to display-awake updates mode")
checkBool(switchMode.1.isKeepingDisplayAwake, true, "switching to display-awake holds the display")
switchMode.0.apply(.displayCanSleep) { _ in }
checkBool(switchMode.1.isKeepingDisplayAwake, false,
          "switching to display-can-sleep releases the display")
checkBool(switchMode.1.isPreventingSystemIdleSleep, true, "mode switches keep the system awake")
checkBool(switchMode.2.preventCount == 1 && switchMode.2.allowCount == 0, true,
          "mode switches leave the lid-close override alone")

let failedSwitchAssertions = FakeWakeAssertions()
let failedSwitchMode = makeWakeController(assertions: failedSwitchAssertions)
failedSwitchMode.0.apply(.displayCanSleep) { _ in }
failedSwitchAssertions.updateDisplayResult = .failure(TestWakeError.failed)
var switchFailureReported = false
failedSwitchMode.0.apply(.displayAwake) { result in
    if case .failure = result { switchFailureReported = true }
}
checkBool(switchFailureReported, true, "failed mode switch is reported")
checkWakeMode(failedSwitchMode.0.mode, .displayCanSleep, "failed mode switch keeps the previous mode")
failedSwitchAssertions.updateDisplayResult = .success(())
failedSwitchMode.0.apply(.displayAwake) { _ in }
checkWakeMode(failedSwitchMode.0.mode, .displayAwake, "failed mode switch can be retried")

// macOS and Awayke share one kernel flag. Clearing it while macOS also needs
// it starts a closed-lid sleep, which blanks the external screen.
var overrideWrites: [Bool] = []
var isBlockedByMacOS = true
let sharedOverrideKeeper = ClamshellWakeKeeper(
    setSleepDisabled: { disabled in
        overrideWrites.append(disabled)
        return .success(())
    },
    isClosedLidSleepBlockedByMacOS: { isBlockedByMacOS }
)
_ = sharedOverrideKeeper.prevent()
_ = sharedOverrideKeeper.allow()
checkBool(overrideWrites == [true], true,
          "turning off leaves the lid override set while macOS needs it")
_ = sharedOverrideKeeper.prevent()
checkBool(overrideWrites == [true, true], true,
          "turning on again after a hand-back sets the lid override again")
isBlockedByMacOS = false
_ = sharedOverrideKeeper.allow()
checkBool(overrideWrites == [true, true, false], true,
          "turning off clears the lid override when macOS does not need it")

// IOPSCopyPowerSourcesInfo returns NULL when macOS has no power information.
// A forced unwrap there crashes this test run.
let monitorWithoutPowerInfo = BatteryMonitor(copyPowerSourcesInfo: { nil })
checkBool(monitorWithoutPowerInfo.currentSnapshot() == nil, true,
          "missing power information gives no battery reading")
checkBool(DesktopMode.isActive(copyPowerSourcesInfo: { nil }), false,
          "missing power information does not count as AC power")

checkSleepSetting()
checkSleepHoldKeeper()
checkRetrying()

if failures > 0 {
    print("\(failures) failing")
    exit(1)
} else {
    print("all passing")
    exit(0)
}
