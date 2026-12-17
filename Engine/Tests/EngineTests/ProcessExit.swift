import Foundation

extension Process {
    /// Waits for the process to exit, polling `isRunning`.
    ///
    /// `waitUntilExit()` spins the calling thread's run loop until Foundation posts the exit. Called from a Swift
    /// concurrency thread, as `async` tests do, it can miss that exit and block forever although the process is gone
    /// (the engine suite hung there, in `TemporaryMongod.stop()`). After `timeout`, the process is killed.
    func waitForExit(timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning, Date() < deadline { usleep(20_000) }
        guard isRunning else { return }
        kill(processIdentifier, SIGKILL)
        let killDeadline = Date().addingTimeInterval(5)
        while isRunning, Date() < killDeadline { usleep(20_000) }
    }
}
