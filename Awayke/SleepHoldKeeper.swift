//
//  SleepHoldKeeper.swift
//  Awayke
//
//  Remembers that Awayke wants system sleep disabled, and asks the helper
//  again when a lost connection made the helper restore it.
//

import Foundation

final class SleepHoldKeeper {
    typealias Sender = (_ disable: Bool) async throws -> Void

    /// The hold could not be restored, so the Mac can sleep.
    var onLost: (() -> Void)?

    private let attempts = 3
    private let send: Sender
    private let pause: () async -> Void
    private var isWanted = false

    init(
        send: @escaping Sender,
        pause: @escaping () async -> Void = { try? await Task.sleep(nanoseconds: 2_000_000_000) }
    ) {
        self.send = send
        self.pause = pause
    }

    func set(_ disable: Bool) async throws {
        // Recorded before sending, so a pending restore sees a turn-off.
        isWanted = disable
        do {
            try await send(disable)
        } catch {
            isWanted = false
            throw error
        }
    }

    /// A sender asks this right before it submits, with no suspension in
    /// between, so a turn-on can't overtake a turn-off.
    func shouldSubmit(_ disable: Bool) -> Bool {
        !disable || isWanted
    }

    func restore() async {
        for attempt in 1...attempts {
            guard isWanted else { return }
            do {
                try await send(true)
                return
            } catch {
                NSLog("Awayke: couldn't restore the sleep setting: \(error.localizedDescription)")
            }
            if attempt < attempts {
                await pause()
            }
        }
        guard isWanted else { return }
        isWanted = false
        onLost?()
    }
}
