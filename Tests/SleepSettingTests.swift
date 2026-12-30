import Foundation
import Security

func checkSleepSetting() {
    checkSleepSettingModes()
    checkLidReevaluation()
    checkSleepHold()
    checkClientRequirement()
}

private func checkSleepSettingModes() {
    // With the helper approved, the system sleep setting is the lid override,
    // because powerd clears the kernel lid flag when a cable changes.
    for target in [WakeMode.displayCanSleep, .displayAwake] {
        let silent = makeWakeController()
        silent.3.canDisableSleepSilently = true
        silent.0.apply(target) { _ in }
        checkWakeMode(silent.0.mode, target, "\(target) turns on through the sleep setting")
        checkBool(silent.3.calls == [true], true, "\(target) disables system sleep")
        checkBool(silent.2.preventCount == 0, true, "\(target) does not rely on the lid flag")
        silent.0.apply(.off) { _ in }
        checkBool(silent.3.calls == [true, false], true, "\(target) off restores system sleep")
        checkBool(silent.2.reevaluateCount == 1, true, "\(target) off makes macOS look at the lid again")
        checkBool(silent.2.allowCount == 0, true, "\(target) off has no lid flag to clear")
    }

    let cancelledSilent = makeWakeController()
    cancelledSilent.3.canDisableSleepSilently = true
    cancelledSilent.3.enableResult = .failure(TestWakeError.failed)
    cancelledSilent.0.apply(.displayAwake) { _ in }
    checkWakeMode(cancelledSilent.0.mode, .off, "failed sleep setting stays off")
    checkBool(cancelledSilent.1.isPreventingSystemIdleSleep, false,
              "failed sleep setting releases assertions")
}

private func checkLidReevaluation() {
    // Turning the sleep setting off does not re-check a closed lid, so the lid
    // flag is set and cleared, unless macOS is keeping the Mac awake itself.
    func reevaluation(blockedByMacOS: Bool, settingStaysOn: Int) -> (writes: [Bool], waits: Int, done: Bool) {
        var writes: [Bool] = []
        var waits = 0
        var done = false
        var reads = settingStaysOn
        let keeper = ClamshellWakeKeeper(
            setSleepDisabled: { writes.append($0); return .success(()) },
            isClosedLidSleepBlockedByMacOS: { blockedByMacOS },
            isSystemSleepDisabled: { reads -= 1; return reads >= 0 },
            schedule: { _, work in waits += 1; work() }
        )
        keeper.reevaluateLid { done = true }
        return (writes, waits, done)
    }

    let plainReevaluation = reevaluation(blockedByMacOS: false, settingStaysOn: 0)
    checkBool(plainReevaluation.writes == [true, false], true, "reevaluation sets and clears the lid flag")
    checkBool(plainReevaluation.done, true, "reevaluation completes")
    let slowReevaluation = reevaluation(blockedByMacOS: false, settingStaysOn: 3)
    checkBool(slowReevaluation.waits == 4 && slowReevaluation.writes == [true, false], true,
              "reevaluation waits until the sleep setting is off")
    let stuckReevaluation = reevaluation(blockedByMacOS: false, settingStaysOn: 1000)
    checkBool(stuckReevaluation.done, true, "reevaluation gives up on a setting that stays on")
    let blockedReevaluation = reevaluation(blockedByMacOS: true, settingStaysOn: 0)
    checkBool(blockedReevaluation.writes.isEmpty && blockedReevaluation.done, true,
              "reevaluation leaves macOS's own lid flag alone")
}

private func checkSleepHold() {
    // The helper owns the sleep setting, so the setting can't outlive the app.
    let markerURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("awayke-marker-\(UUID().uuidString)")
    var helperWrites: [Bool] = []
    var helperWriteError: NSError?
    var failRestore = false
    func makeSleepHold() -> SleepHold {
        SleepHold(write: { helperWrites.append($0); return $0 || failRestore ? helperWriteError : nil },
                  markerURL: markerURL)
    }
    var markerExists: Bool { FileManager.default.fileExists(atPath: markerURL.path) }

    let hold = makeSleepHold()
    _ = hold.recover()
    checkBool(helperWrites.isEmpty, true, "helper leaves a setting it did not make")
    _ = hold.set(true, owner: 1)
    checkBool(helperWrites == [true] && markerExists, true, "helper records the setting it makes")
    _ = hold.ownerGone(2)
    checkBool(helperWrites == [true], true, "another client leaving changes nothing")
    _ = hold.ownerGone(1)
    checkBool(helperWrites == [true, false] && !markerExists, true,
              "helper restores sleep when Awayke dies")

    helperWrites = []
    _ = hold.set(true, owner: 1)
    _ = hold.set(false, owner: 1)
    _ = hold.ownerGone(1)
    checkBool(helperWrites == [true, false], true, "a released setting is not restored twice")

    helperWrites = []
    _ = hold.set(true, owner: 1)
    _ = makeSleepHold().recover()
    checkBool(helperWrites == [true, false] && !markerExists, true,
              "helper restores sleep after a restart")

    _ = hold.set(true, owner: 1)
    helperWriteError = NSError(domain: "test", code: 1)
    helperWrites = []
    failRestore = true
    checkBool(hold.ownerGone(1) != nil && markerExists, true,
              "a failed restore is reported and keeps the record")
    failRestore = false
    checkBool(makeSleepHold().recover() == nil && !markerExists, true,
              "the next start restores what failed")

    checkBool(hold.set(true, owner: 1) != nil && !markerExists, true,
              "a failed setting leaves no record")
    helperWriteError = nil
}

private func checkClientRequirement() {
    // Only the app that carries the helper may use it.
    var calculatorCode: SecStaticCode?
    SecStaticCodeCreateWithPath(
        URL(fileURLWithPath: "/System/Applications/Calculator.app") as CFURL, [], &calculatorCode)
    let requirementText = ClientRequirement.string(
        forAppAt: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
    checkBool(requirementText?.isEmpty == false, true, "helper derives a requirement from its app")
    var requirement: SecRequirement?
    SecRequirementCreateWithString((requirementText ?? "never") as CFString, [], &requirement)
    var otherCode: SecStaticCode?
    SecStaticCodeCreateWithPath(URL(fileURLWithPath: "/bin/ls") as CFURL, [], &otherCode)
    checkBool(SecStaticCodeCheckValidity(calculatorCode!, [], requirement!) == errSecSuccess, true,
              "the app meets the requirement")
    checkBool(SecStaticCodeCheckValidity(otherCode!, [], requirement!) != errSecSuccess, true,
              "another program does not meet it")
}
