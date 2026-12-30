//
//  HelperPolicy.swift
//  AwaykeHelper
//
//  What the privileged helper decides: when the system sleep setting is
//  restored, and which program may ask for it to change.
//

import Foundation
import Security

/// Holds the system sleep setting for one client, so the setting can't outlive
/// it. The setting survives a restart, so a marker file records that the helper
/// made it. Not thread safe; the caller serializes.
final class SleepHold {
    typealias Writer = (_ disabled: Bool) -> NSError?

    private let write: Writer
    private let markerURL: URL
    private var owner: AnyHashable?

    init(write: @escaping Writer, markerURL: URL) {
        self.write = write
        self.markerURL = markerURL
    }

    func set(_ disabled: Bool, owner: AnyHashable) -> NSError? {
        guard disabled else { return release() }

        // Recorded before writing, so a crash in between still restores sleep.
        do {
            try Data().write(to: markerURL)
        } catch {
            return error as NSError
        }
        if let error = write(true) {
            _ = release()
            return error
        }
        self.owner = owner
        return nil
    }

    /// Returns the error when sleep could not be restored.
    func ownerGone(_ goneOwner: AnyHashable) -> NSError? {
        guard goneOwner == owner else { return nil }
        return release()
    }

    /// Restores sleep if an earlier helper process left it disabled.
    func recover() -> NSError? {
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return nil }
        return release()
    }

    private func release() -> NSError? {
        if let error = write(false) {
            return error
        }
        owner = nil
        try? FileManager.default.removeItem(at: markerURL)
        return nil
    }
}

enum ClientRequirement {

    /// The designated requirement of the app that carries the helper. For an
    /// ad-hoc build that pins the exact binary, for a signed build the
    /// identifier and team.
    static func string(forAppAt appURL: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }

        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess,
              let requirement else { return nil }

        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }
}
