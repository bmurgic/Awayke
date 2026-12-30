//
//  main.swift
//  AwaykeHelper
//
//  Privileged launchd daemon installed via SMAppService. launchd does not
//  restrict who may connect, so the listener requires the client to be the
//  app that carries this helper.
//

import Foundation

final class HelperTool: NSObject, NSXPCListenerDelegate {

    private let listener = NSXPCListener(machServiceName: AwaykeHelperConstants.label)
    private let queue = DispatchQueue(label: "daemonphantom.Awayke.Helper.sleep")
    private let hold = SleepHold(
        write: writeSleepDisabled,
        markerURL: URL(fileURLWithPath: "/var/db/daemonphantom.Awayke.sleep-disabled")
    )

    func run() {
        queue.sync { restartIfSleepStaysDisabled(hold.recover()) }
        listener.delegate = self
        listener.resume()
        RunLoop.current.run()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement = ClientRequirement.string(forAppAt: containingAppURL()) else {
            NSLog("Awayke helper: refused a client, the app's signature can't be read.")
            return false
        }
        connection.setCodeSigningRequirement(requirement)

        let client = ClientSession(queue: queue, hold: hold)
        connection.exportedInterface = NSXPCInterface(with: AwaykeHelperProtocol.self)
        connection.exportedObject = client
        connection.invalidationHandler = client.disconnected
        // The app's end is gone or going; invalidating makes both cases one.
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
        return true
    }

    /// The helper runs from Awayke.app/Contents/MacOS.
    private func containingAppURL() -> URL {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        _NSGetExecutablePath(&path, &size)
        return URL(fileURLWithPath: String(cString: path))
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

/// One connected app. Its disconnect releases whatever it held.
final class ClientSession: NSObject, AwaykeHelperProtocol {
    private let id = UUID()
    private let queue: DispatchQueue
    private let hold: SleepHold

    init(queue: DispatchQueue, hold: SleepHold) {
        self.queue = queue
        self.hold = hold
    }

    func setSleepDisabled(_ disable: Bool, reply: @escaping (NSError?) -> Void) {
        queue.async { reply(self.hold.set(disable, owner: self.id)) }
    }

    func version(reply: @escaping (Int) -> Void) {
        reply(AwaykeHelperConstants.version)
    }

    func retire(reply: @escaping () -> Void) {
        queue.async {
            restartIfSleepStaysDisabled(self.hold.recover())
            reply()
            // Leaves time for the reply to reach the app.
            self.queue.asyncAfter(deadline: .now() + 0.2) { exit(EXIT_SUCCESS) }
        }
    }

    func disconnected() {
        queue.async { restartIfSleepStaysDisabled(self.hold.ownerGone(self.id)) }
    }
}

/// launchd restarts a helper that exits with a failure, and the new one tries
/// again from the marker file.
private func restartIfSleepStaysDisabled(_ error: NSError?) {
    guard let error else { return }
    NSLog("Awayke helper: couldn't restore sleep: \(error.localizedDescription)")
    exit(EXIT_FAILURE)
}

private func writeSleepDisabled(_ disable: Bool) -> NSError? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = ["-a", "disablesleep", disable ? "1" : "0"]

    let errPipe = Pipe()
    process.standardError = errPipe

    do {
        try process.run()
    } catch {
        return error as NSError
    }

    process.waitUntilExit()

    if process.terminationStatus == 0 {
        return nil
    }

    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
    let message = String(data: data, encoding: .utf8) ?? "pmset failed"
    return NSError(
        domain: "daemonphantom.Awayke.Helper",
        code: Int(process.terminationStatus),
        userInfo: [NSLocalizedDescriptionKey: message]
    )
}

HelperTool().run()
