import Foundation

protocol WakeAssertionControlling: AnyObject {
    func prevent(shouldKeepDisplayAwake: Bool) -> Result<Void, Error>
    func updateDisplayAssertion(
        shouldKeepDisplayAwake: Bool
    ) -> Result<Void, Error>
    func allow()
}

protocol ClamshellSleepControlling: AnyObject {
    func prevent() -> Result<Void, Error>
    func allow() -> Result<Void, Error>
    func reevaluateLid(completion: @escaping () -> Void)
}

protocol SystemSleepControlling: AnyObject {
    /// False when changing the setting would ask for an admin password.
    var canDisableSleepSilently: Bool { get }
    func disableSleep(_ disable: Bool,
                      completion: @escaping (Result<Void, Error>) -> Void)
}

enum WakeModeControllerError: LocalizedError {
    case transitionInProgress

    var errorDescription: String? {
        "Awayke is already changing wake mode."
    }
}

final class WakeModeController {
    private let assertions: WakeAssertionControlling
    private let clamshell: ClamshellSleepControlling
    private let systemSleep: SystemSleepControlling

    private(set) var mode = WakeMode.off
    private var isSystemSleepDisabled = false
    private var isTransitioning = false

    init(assertions: WakeAssertionControlling,
         clamshell: ClamshellSleepControlling,
         systemSleep: SystemSleepControlling) {
        self.assertions = assertions
        self.clamshell = clamshell
        self.systemSleep = systemSleep
    }

    func apply(_ target: WakeMode,
               completion: @escaping (Result<Void, Error>) -> Void) {
        guard !isTransitioning else {
            completion(.failure(WakeModeControllerError.transitionInProgress))
            return
        }
        guard target != mode else {
            completion(.success(()))
            return
        }

        isTransitioning = true
        switch target {
        case .off:
            turnOff(completion: completion)
        case .displayCanSleep, .displayAwake:
            if mode.isActive {
                switchDisplayBehavior(to: target, completion: completion)
            } else {
                activate(target, completion: completion)
            }
        }
    }

    /// The system and lid-close overrides are already on, so only the
    /// display assertion changes.
    private func switchDisplayBehavior(
        to target: WakeMode,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        switch assertions.updateDisplayAssertion(
            shouldKeepDisplayAwake: target == .displayAwake
        ) {
        case .success:
            finish(mode: target, completion: completion)
        case .failure(let error):
            finish(error: error, completion: completion)
        }
    }

    private func activate(
        _ target: WakeMode,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        if case .failure(let error) = assertions.prevent(
            shouldKeepDisplayAwake: target == .displayAwake
        ) {
            finish(error: error, completion: completion)
            return
        }

        // The system sleep setting is the override that holds: powerd clears
        // the lid flag whenever a charger or screen is connected or removed.
        // The lid flag is only for a Mac without an approved helper.
        if systemSleep.canDisableSleepSilently {
            disableSystemSleep(for: target, completion: completion)
            return
        }

        switch clamshell.prevent() {
        case .success:
            isSystemSleepDisabled = false
            finish(mode: target, completion: completion)
        case .failure:
            _ = clamshell.allow()
            disableSystemSleep(for: target, completion: completion)
        }
    }

    private func disableSystemSleep(
        for target: WakeMode,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        systemSleep.disableSleep(true) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.isSystemSleepDisabled = true
                self.finish(mode: target, completion: completion)
            case .failure(let error):
                self.assertions.allow()
                self.finish(error: error, completion: completion)
            }
        }
    }

    private func turnOff(completion: @escaping (Result<Void, Error>) -> Void) {
        guard mode != .off else {
            finish(mode: .off, completion: completion)
            return
        }

        if isSystemSleepDisabled {
            systemSleep.disableSleep(false) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    self.isSystemSleepDisabled = false
                    self.assertions.allow()
                    self.clamshell.reevaluateLid {
                        self.finish(mode: .off, completion: completion)
                    }
                case .failure(let error):
                    self.finish(error: error, completion: completion)
                }
            }
            return
        }

        if case .failure(let error) = clamshell.allow() {
            finish(error: error, completion: completion)
            return
        }
        assertions.allow()
        finish(mode: .off, completion: completion)
    }

    private func finish(mode: WakeMode,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        self.mode = mode
        isTransitioning = false
        completion(.success(()))
    }

    private func finish(error: Error,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        isTransitioning = false
        completion(.failure(error))
    }
}
