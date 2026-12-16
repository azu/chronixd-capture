import XCTest
@testable import chronixd_capture

final class AudioInputRecoveryTests: XCTestCase {
    func testInitialSilenceWithoutBuffersAndStartWithoutRecovery() {
        var monitor = AudioInputRecovery()
        monitor.start(now: 100)
        XCTAssertNil(monitor.check(now: 129, lastBuffer: nil))
        XCTAssertEqual(monitor.check(now: 130, lastBuffer: nil), .restart(attempt: 1))
        monitor.didRestart(success: true, now: 131)
        XCTAssertNil(monitor.check(now: 160, lastBuffer: nil))
        XCTAssertEqual(monitor.check(now: 161, lastBuffer: nil), .restart(attempt: 1))
    }

    func testBuffersKeepCaptureAliveWithoutSpeech() {
        var monitor = AudioInputRecovery()
        monitor.start(now: 0)
        for second in 1...600 {
            XCTAssertNil(monitor.check(now: Double(second), lastBuffer: Double(second)))
        }
        XCTAssertNil(monitor.check(now: 629, lastBuffer: 600))
        XCTAssertEqual(monitor.check(now: 630, lastBuffer: 600), .restart(attempt: 1))
        monitor.didRestart(success: true, now: 630)
        XCTAssertNil(monitor.check(now: 631, lastBuffer: 600))
        XCTAssertEqual(monitor.check(now: 632, lastBuffer: 631), .recovered)
        XCTAssertNil(monitor.check(now: 633, lastBuffer: 631))
        XCTAssertEqual(monitor.check(now: 661, lastBuffer: 631), .restart(attempt: 1))
    }

    func testRetryAfterFiveFailedAttempts() {
        var monitor = AudioInputRecovery()
        monitor.start(now: 0)
        for attempt in 1...5 {
            let now = 40 + Double(attempt - 1) * 0.5
            XCTAssertEqual(monitor.check(now: now, lastBuffer: 10), .restart(attempt: attempt))
            monitor.didRestart(success: false, now: now)
            XCTAssertNil(monitor.check(now: now + 0.49, lastBuffer: 10))
        }
        XCTAssertNil(monitor.check(now: 71, lastBuffer: 10))
        XCTAssertEqual(monitor.check(now: 72, lastBuffer: 10), .restart(attempt: 1))
    }

    func testConfigurationChangeAndQueuedRetriesRespectShutdown() {
        var monitor = AudioInputRecovery()
        XCTAssertNil(monitor.check(now: 0, lastBuffer: nil, configurationChanged: true))
        monitor.start(now: 1)
        XCTAssertEqual(monitor.check(now: 3, lastBuffer: 2, configurationChanged: true), .restart(attempt: 1))
        monitor.didRestart(success: false, now: 3)
        monitor.stop()
        XCTAssertNil(monitor.check(now: 3.5, lastBuffer: 2))
        XCTAssertNil(monitor.check(now: 60, lastBuffer: 2, configurationChanged: true))
    }
}
