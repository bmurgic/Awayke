//
//  AwaykeHelperProtocol.swift
//

import Foundation

@objc public protocol AwaykeHelperProtocol {
    func setSleepDisabled(_ disable: Bool, reply: @escaping (NSError?) -> Void)
    func version(reply: @escaping (Int) -> Void)
}

public enum AwaykeHelperConstants {
    public static let machServiceName = "daemonphantom.Awayke.Helper"
    /// Raise when the helper's behavior changes, so the app replaces a helper
    /// that is still running from before an update.
    public static let version = 2
}
