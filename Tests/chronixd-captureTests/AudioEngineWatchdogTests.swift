import Foundation
import XCTest
@testable import chronixd_capture

final class AudioEngineWatchdogTests: XCTestCase {
    func testBlockedAudioOperationCanBeInterruptedFromAnotherQueue() {
        let fired = DispatchSemaphore(value: 0)
        let watchdog = AudioEngineWatchdog(timeout: 0.03) { fired.signal() }
        watchdog.watching {
            XCTAssertEqual(fired.wait(timeout: .now() + 2), .success)
        }
    }

    func testReturningThrowingAndStoppingDisarmTheDeadline() {
        let fired = DispatchSemaphore(value: 0)
        let watchdog = AudioEngineWatchdog(timeout: 0.05) { fired.signal() }
        XCTAssertEqual(watchdog.watching { 42 }, 42)
        XCTAssertThrowsError(try watchdog.watching { throw CaptureError.noCompatibleAudioFormat })
        XCTAssertEqual(fired.wait(timeout: .now() + 0.15), .timedOut)
        watchdog.watching {
            watchdog.stop()
            XCTAssertEqual(fired.wait(timeout: .now() + 0.15), .timedOut)
        }
    }

    func testRelaunchCooldownDoesNotShortenTheNormalTimeout() {
        XCTAssertEqual(AudioEngineWatchdog.delay(now: 10, previous: nil, timeout: 45), 45)
        XCTAssertEqual(AudioEngineWatchdog.delay(now: 120, previous: 100, timeout: 45), 280)
        XCTAssertEqual(AudioEngineWatchdog.delay(now: 380, previous: 100, timeout: 45), 45)
        XCTAssertEqual(AudioEngineWatchdog.delay(now: 9, previous: 100, timeout: 45), 45)
    }
}
