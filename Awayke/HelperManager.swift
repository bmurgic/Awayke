//
//  HelperManager.swift
//  Awayke
//

import Foundation
import ServiceManagement
import AppKit

enum HelperState: Equatable {
    case notRegistered
    case awaitingApproval
    case enabled
    case notFound
}

enum HelperError: LocalizedError {
    case helperUnavailable
    case connectionFailed(String)
    case remoteError(Error)
    case sleepHoldLost
    case sleepHoldUncleared(Error)

    var errorDescription: String? {
        switch self {
        case .helperUnavailable:
            return "Awayke's privileged helper isn't approved yet."
        case .connectionFailed(let detail):
            return "Couldn't connect to Awayke's helper: \(detail)"
        case .remoteError(let underlying):
            return underlying.localizedDescription
        case .sleepHoldLost:
            return "Lost the connection to Awayke's helper, so Awayke turned itself off."
        case .sleepHoldUncleared(let underlying):
            return "Lost the connection to Awayke's helper and couldn't turn Awayke off, so don't "
                + "rely on the icon: your Mac may sleep, or may be unable to. Turn Awayke off again. "
                + "(\(underlying.localizedDescription))"
        }
    }
}

final class HelperManager {

    static let shared = HelperManager()

    /// macOS refuses a registration that follows an unregistration too closely.
    private let registrationPauses: [Double] = [1, 2, 4]
    private let retirementPause = 1.0
    private let service: SMAppService
    private var connection: NSXPCConnection?
    private lazy var holdKeeper = SleepHoldKeeper { [unowned self] disable in
        try await send(disable)
    }

    var onSleepHoldLost: (() -> Void)? {
        get { holdKeeper.onLost }
        set { holdKeeper.onLost = newValue }
    }

    private init() {
        self.service = SMAppService.daemon(plistName: AwaykeHelperConstants.plistName)
    }

    var state: HelperState {
        switch service.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .awaitingApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    var isUsable: Bool { state == .enabled }

    /// Idempotent. Calling on a fresh install triggers the OS approval flow
    /// and surfaces the helper in System Settings → Login Items.
    func register() {
        do {
            try service.register()
        } catch {
            NSLog("Awayke: SMAppService.register() failed: \((error as NSError).localizedDescription)")
        }
    }

    func revealInSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func unregister() {
        do {
            try service.unregister()
        } catch {
            NSLog("Awayke: SMAppService.unregister() failed: \((error as NSError).localizedDescription)")
        }
    }

    func setSleepDisabled(_ disable: Bool) async throws {
        try await holdKeeper.set(disable)
    }

    private func send(_ disable: Bool) async throws {
        try await call { (proxy, finish: @escaping (Result<Void, Error>) -> Void) in
            guard holdKeeper.shouldSubmit(disable) else {
                finish(.success(()))
                return
            }
            proxy.setSleepDisabled(disable) { remoteError in
                if let remoteError {
                    finish(.failure(HelperError.remoteError(remoteError)))
                } else {
                    finish(.success(()))
                }
            }
        }
    }

    /// An update replaces the app's files but not the running helper. One that
    /// answers is asked to exit. One that doesn't is registered again.
    func replaceOutdatedHelper() async {
        guard isUsable else { return }
        let runningVersion = try? await call { (proxy, finish: @escaping (Result<Int, Error>) -> Void) in
            proxy.version { finish(.success($0)) }
        }
        guard runningVersion != AwaykeHelperConstants.version else { return }

        do {
            if runningVersion == nil {
                invalidateConnection()
                try await service.unregister()
                try await retrying(pauses: registrationPauses, pause: sleep(seconds:)) {
                    try service.register()
                }
            } else {
                try await call { (proxy, finish: @escaping (Result<Void, Error>) -> Void) in
                    proxy.retire { finish(.success(())) }
                }
                await sleep(seconds: retirementPause)
                invalidateConnection()
            }
        } catch {
            NSLog("Awayke: replacing the outdated helper failed: \(error.localizedDescription)")
        }
    }

    /// Removes the helper of an older release, which would otherwise be left
    /// for launchd to keep retrying.
    func removeLegacyHelper() async {
        let legacy = SMAppService.daemon(plistName: AwaykeHelperConstants.legacyPlistName)
        do {
            try await legacy.unregister()
        } catch {
            // Also the answer when there was nothing to remove.
            NSLog("Awayke: no old helper removed: \(error.localizedDescription)")
        }
    }

    private func sleep(seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Exactly one of the reply or the connection's error handler runs.
    private func call<Value>(
        _ body: (AwaykeHelperProtocol, @escaping (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        guard isUsable else { throw HelperError.helperUnavailable }

        let openConnection = connection ?? makeConnection()
        connection = openConnection

        return try await withCheckedThrowingContinuation { continuation in
            let proxy = openConnection.remoteObjectProxyWithErrorHandler { error in
                continuation.resume(throwing: HelperError.connectionFailed(error.localizedDescription))
            } as? AwaykeHelperProtocol
            guard let proxy else {
                continuation.resume(throwing: HelperError.connectionFailed(
                    "Couldn't cast remote proxy to AwaykeHelperProtocol"))
                return
            }
            body(proxy) { continuation.resume(with: $0) }
        }
    }

    private func invalidateConnection() {
        connection?.invalidate()
        connection = nil
    }

    /// The helper restores sleep when it restarts or loses the app, so a lost
    /// connection has to ask again.
    private func restoreHoldOnNewConnection(from interrupted: NSXPCConnection?) {
        // A replaced connection reports late and must not drop the new one.
        guard connection === interrupted else { return }
        invalidateConnection()
        Task {
            await holdKeeper.restore()
        }
    }

    private func makeConnection() -> NSXPCConnection {
        let conn = NSXPCConnection(machServiceName: AwaykeHelperConstants.label, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: AwaykeHelperProtocol.self)
        conn.invalidationHandler = { [weak self, weak conn] in
            // A replaced connection reports late and must not drop the new one.
            DispatchQueue.main.async {
                if self?.connection === conn {
                    self?.connection = nil
                }
            }
        }
        conn.interruptionHandler = { [weak self, weak conn] in
            DispatchQueue.main.async { self?.restoreHoldOnNewConnection(from: conn) }
        }
        conn.resume()
        return conn
    }
}
