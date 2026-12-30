import Foundation
import IOKit

private let setClamshellSleepStateSelector: UInt32 = 12

enum ClamshellWakeError: LocalizedError {
    case rootDomainUnavailable
    case connectionFailed(code: kern_return_t)
    case selectorFailed(code: IOReturn)

    var errorDescription: String? {
        switch self {
        case .rootDomainUnavailable:
            return "Couldn't find the macOS power-management service."
        case .connectionFailed(let code):
            return "Couldn't connect to macOS power management (IOKit \(code))."
        case .selectorFailed(let code):
            return "macOS rejected the lid-close wake override (IOKit \(code))."
        }
    }
}

final class ClamshellWakeKeeper: ClamshellSleepControlling {
    typealias SleepOverrideWriter = (_ disabled: Bool) -> Result<Void, Error>

    private let maintenanceInterval: TimeInterval = 1
    private let setSleepDisabled: SleepOverrideWriter
    private let isClosedLidSleepBlockedByMacOS: () -> Bool
    private var maintenanceTimer: Timer?

    init(
        setSleepDisabled: @escaping SleepOverrideWriter = writeClamshellSleepDisabled,
        isClosedLidSleepBlockedByMacOS: @escaping () -> Bool = { DesktopMode.isActive() }
    ) {
        self.setSleepDisabled = setSleepDisabled
        self.isClosedLidSleepBlockedByMacOS = isClosedLidSleepBlockedByMacOS
    }

    func prevent() -> Result<Void, Error> {
        guard maintenanceTimer == nil else { return .success(()) }

        switch setSleepDisabled(true) {
        case .success:
            let timer = Timer(timeInterval: maintenanceInterval, repeats: true) {
                [weak self] _ in
                _ = self?.setSleepDisabled(true)
            }
            RunLoop.main.add(timer, forMode: .common)
            maintenanceTimer = timer
            return .success(())
        case .failure(let error):
            return .failure(error)
        }
    }

    /// powerd uses the same kernel flag to keep a closed Mac awake while an
    /// external screen is connected, and writes it only when its own answer
    /// changes. Clearing the flag then would put the Mac to sleep, so leave it
    /// set. powerd clears it when the screen or the power is disconnected.
    func allow() -> Result<Void, Error> {
        if !isClosedLidSleepBlockedByMacOS(),
           case .failure(let error) = setSleepDisabled(false) {
            return .failure(error)
        }
        maintenanceTimer?.invalidate()
        maintenanceTimer = nil
        return .success(())
    }

    deinit {
        _ = allow()
    }
}

private func writeClamshellSleepDisabled(_ disabled: Bool) -> Result<Void, Error> {
    let rootDomain = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceMatching("IOPMrootDomain")
    )
    guard rootDomain != IO_OBJECT_NULL else {
        return .failure(ClamshellWakeError.rootDomainUnavailable)
    }
    defer { IOObjectRelease(rootDomain) }

    var connection = io_connect_t(IO_OBJECT_NULL)
    let openResult = IOServiceOpen(
        rootDomain,
        mach_task_self_,
        0,
        &connection
    )
    guard openResult == KERN_SUCCESS else {
        return .failure(ClamshellWakeError.connectionFailed(code: openResult))
    }
    defer { IOServiceClose(connection) }

    var input: UInt64 = disabled ? 1 : 0
    var outputCount: UInt32 = 0
    let selectorResult = IOConnectCallScalarMethod(
        connection,
        setClamshellSleepStateSelector,
        &input,
        1,
        nil,
        &outputCount
    )
    guard selectorResult == kIOReturnSuccess else {
        return .failure(ClamshellWakeError.selectorFailed(code: selectorResult))
    }
    return .success(())
}
