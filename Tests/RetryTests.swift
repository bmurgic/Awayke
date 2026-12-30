import Foundation

private struct Refused: Error {}

func checkRetrying() {
    finish {
        func run(failures: Int) async -> (attempts: Int, pauses: [Double], failed: Bool) {
            var attempts = 0
            var pauses: [Double] = []
            var failed = false
            do {
                try await retrying(pauses: [1, 2], pause: { pauses.append($0) }) {
                    attempts += 1
                    if attempts <= failures {
                        throw Refused()
                    }
                }
            } catch {
                failed = true
            }
            return (attempts, pauses, failed)
        }

        let first = await run(failures: 0)
        checkBool(first == (1, [], false), true, "a success is not repeated")
        let later = await run(failures: 2)
        checkBool(later == (3, [1, 2], false), true, "a refusal is tried again after each pause")
        let never = await run(failures: 9)
        checkBool(never == (3, [1, 2], true), true, "the last refusal is reported")
    }
}
