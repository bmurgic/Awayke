//
//  Retry.swift
//  Awayke
//

/// Runs `operation`, and again after each pause while it keeps failing. The
/// last error is thrown.
func retrying(
    pauses: [Double],
    pause: (Double) async -> Void,
    operation: () throws -> Void
) async throws {
    for seconds in pauses {
        do {
            try operation()
            return
        } catch {
            await pause(seconds)
        }
    }
    try operation()
}
