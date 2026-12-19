import Darwin
import Foundation
import Synchronization

/// Core Audio can block inside inputNode, preventing the engine queue's own retries.
/// Only time calls into the engine. Silence, media playback and sleep are not failures.
final class AudioEngineWatchdog: Sendable {
    private struct State {
        var deadline: TimeInterval?
        var stopped = false
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "chronixd.microphone.watchdog")
    private let timeout: TimeInterval
    private let restart: @Sendable () -> Void
    private static let restartKey = "CHRONIXD_AUDIO_RESTART_UPTIME"

    init(timeout: TimeInterval = 45, restart: @escaping @Sendable () -> Void = AudioEngineWatchdog.relaunch) {
        self.timeout = timeout
        self.restart = restart
    }

    func watching<T>(_ operation: () throws -> T) rethrows -> T {
        let now = ProcessInfo.processInfo.systemUptime
        let previous = ProcessInfo.processInfo.environment[Self.restartKey].flatMap(Double.init)
        let delay = Self.delay(now: now, previous: previous, timeout: timeout)
        let deadline = now + delay
        state.withLock { $0.deadline = deadline }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let expired = self.state.withLock { !$0.stopped && $0.deadline == deadline }
            if expired { self.restart() }
        }
        defer { state.withLock { $0.deadline = nil } }
        return try operation()
    }

    func stop() {
        state.withLock { $0.stopped = true }
    }

    static func delay(now: TimeInterval, previous: TimeInterval?, timeout: TimeInterval) -> TimeInterval {
        guard let previous, previous <= now else { return timeout }
        return max(timeout, previous + 300 - now)
    }

    /// Replace the process image without orphaning the terminal's supervisor or
    /// inheriting the old signal pipe, audio devices or data files.
    static func relaunch() {
        FileHandle.standardError.write(Data("[capture] Audio engine unresponsive, restarting capture (pid=\(getpid()))\n".utf8))
        guard let path = Bundle.main.executablePath else { return }
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { return }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] where fcntl(fd, F_GETFD) >= 0 {
            guard posix_spawn_file_actions_addinherit_np(&actions, fd) == 0 else { return }
        }
        guard setenv(restartKey, String(ProcessInfo.processInfo.systemUptime), 1) == 0 else { return }
        let error = posix_spawn(nil, path, &actions, &attributes, CommandLine.unsafeArgv, environ)
        FileHandle.standardError.write(Data("[capture] Failed to restart capture (errno=\(error))\n".utf8))
    }
}
