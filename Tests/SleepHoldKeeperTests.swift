import Foundation

/// Runs async work to completion from the synchronous test script.
private func finish(_ work: @escaping @MainActor () async -> Void) {
    var isDone = false
    Task { @MainActor in
        await work()
        isDone = true
    }
    while !isDone {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
}

private struct SendFailed: Error {}

/// The app side of the hold: what it asks the helper after losing it.
func checkSleepHoldKeeper() {
    finish {
        var sent: [Bool] = []
        var failuresLeft = 0
        var lostCount = 0
        var duringPause: () async -> Void = {}
        var beforeSubmit: () async -> Void = {}
        var keeper: SleepHoldKeeper!
        keeper = SleepHoldKeeper(
            send: { disable in
                // Like the real sender, which may be suspended before it
                // submits and asks right before it does.
                if disable {
                    await beforeSubmit()
                }
                guard keeper.shouldSubmit(disable) else { return }
                sent.append(disable)
                if failuresLeft > 0 {
                    failuresLeft -= 1
                    throw SendFailed()
                }
            },
            pause: { await duringPause() }
        )
        keeper.onLost = { lostCount += 1 }

        await keeper.restore()
        checkBool(sent.isEmpty, true, "nothing is restored while nothing is held")

        try? await keeper.set(true)
        sent = []
        failuresLeft = 2
        await keeper.restore()
        checkBool(sent == [true, true, true] && lostCount == 0, true,
                  "a failed restore is tried again")

        sent = []
        failuresLeft = 1
        duringPause = { try? await keeper.set(false) }
        await keeper.restore()
        checkBool(sent == [true, false], true, "a turn-off wins over a pending restore")

        duringPause = {}
        try? await keeper.set(true)
        sent = []
        beforeSubmit = { try? await keeper.set(false) }
        await keeper.restore()
        checkBool(sent == [false], true, "a turn-off before submission stops the restore")
        beforeSubmit = {}

        try? await keeper.set(true)
        sent = []
        failuresLeft = 100
        await keeper.restore()
        checkBool(sent.count == 3 && lostCount == 1, true, "a lost hold is reported once")
        sent = []
        await keeper.restore()
        checkBool(sent.isEmpty, true, "a lost hold is not restored behind the user's back")
    }
}
