enum StatusClickAction: Equatable {
    case singleClick
    case doubleClick
}

/// Both active modes keep the Mac awake, including with the lid closed.
/// They differ only in whether the display may sleep.
enum WakeMode: Equatable {
    case off
    case displayCanSleep
    case displayAwake

    var isActive: Bool {
        self != .off
    }

    /// The mode for a session started from the menu, which does not choose
    /// a display behavior itself.
    var modeForNewSession: WakeMode {
        switch self {
        case .off, .displayCanSleep:
            return .displayCanSleep
        case .displayAwake:
            return .displayAwake
        }
    }

    func target(after action: StatusClickAction) -> WakeMode {
        switch (self, action) {
        case (.off, .singleClick):
            return .displayCanSleep
        case (.displayCanSleep, .singleClick), (.displayAwake, .singleClick):
            return .off
        case (.off, .doubleClick), (.displayCanSleep, .doubleClick):
            return .displayAwake
        case (.displayAwake, .doubleClick):
            return .off
        }
    }
}
