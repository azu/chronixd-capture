import Foundation

/// Times are seconds of system uptime, so sleep and wall-clock changes don't trigger retries.
struct AudioInputRecovery {
    enum Action: Equatable {
        case restart(attempt: Int)
        case recovered
    }

    static let maxAttempts = 5
    private var deadline: TimeInterval?
    private var attempt = 0
    private var restartTime: TimeInterval?

    mutating func start(now: TimeInterval) {
        deadline = now + 30
    }

    mutating func stop() {
        self = Self()
    }

    mutating func check(now: TimeInterval, lastBuffer: TimeInterval?, configurationChanged: Bool = false) -> Action? {
        guard var due = deadline else { return nil }
        if configurationChanged {
            attempt = 0
        } else {
            if let lastBuffer {
                if let restartTime, lastBuffer > restartTime {
                    self.restartTime = nil
                    attempt = 0
                    deadline = lastBuffer + 30
                    return .recovered
                }
                if restartTime == nil { due = max(due, lastBuffer + 30) }
            }
            guard now >= due else { return nil }
        }
        restartTime = now
        attempt += 1
        return .restart(attempt: attempt)
    }

    mutating func didRestart(success: Bool, now: TimeInterval) {
        guard deadline != nil else { return }
        if success || attempt == Self.maxAttempts {
            attempt = 0
            deadline = now + 30
        } else {
            deadline = now + 0.5
        }
    }
}
