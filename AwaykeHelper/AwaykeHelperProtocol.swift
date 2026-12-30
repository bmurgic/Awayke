//
//  AwaykeHelperProtocol.swift
//

import Foundation

@objc public protocol AwaykeHelperProtocol {
    func setSleepDisabled(_ disable: Bool, reply: @escaping (NSError?) -> Void)
    func version(reply: @escaping (Int) -> Void)
    /// Asks the helper to exit, so launchd starts the installed one.
    func retire(reply: @escaping () -> Void)
}

public enum AwaykeHelperConstants {
    /// The launchd label, plist name and Mach service. macOS records the
    /// signature of the first helper registered under a label, so a change of
    /// signing identity needs a new one.
    public static let label = "daemonphantom.Awayke.SleepHelper"
    public static let plistName = label + ".plist"
    /// Registered by releases before the sleep setting was the lid override.
    public static let legacyPlistName = "daemonphantom.Awayke.Helper.plist"
    /// Raise when the helper's behavior changes, so the app replaces a helper
    /// that is still running from before an update.
    public static let version = 2
}
