import Foundation
import XCTest
@testable import WeShareKit

final class BatchProgressTests: XCTestCase {
    private func progress(total: Int, succeeded: Int = 0, failed: Int = 0,
                          inFlightWork: Double = 0, elapsed: TimeInterval = 0) -> BatchProgress {
        var p = BatchProgress()
        p.total = total
        p.succeeded = succeeded
        p.failed = failed
        p.inFlightWork = inFlightWork
        p.elapsed = elapsed
        return p
    }

    func testFractionCountsFinishedFilesAndPartOfThoseInFlight() {
        let p = progress(total: 10, succeeded: 3, failed: 1, inFlightWork: 0.5)
        XCTAssertEqual(p.finished, 4)
        XCTAssertEqual(p.fraction, 0.45, accuracy: 0.0001)
        XCTAssertFalse(p.isComplete)
    }

    func testEmptyBatchHasZeroFraction() {
        XCTAssertEqual(BatchProgress().fraction, 0)
    }

    func testBatchIsCompleteWhenEveryFileSucceededOrFailed() {
        let p = progress(total: 5, succeeded: 4, failed: 1)
        XCTAssertTrue(p.isComplete)
        XCTAssertEqual(p.fraction, 1)
    }

    func testTimeLeftFollowsTheAveragePaceSoFar() throws {
        // 100 of 1000 files in 10 minutes: the other 900 need 90 more minutes.
        let p = progress(total: 1000, succeeded: 100, elapsed: 600)
        XCTAssertEqual(try XCTUnwrap(p.secondsRemaining), 5400, accuracy: 0.001)
    }

    func testFailedFilesCountAsProcessedForTimeLeft() throws {
        let p = progress(total: 100, succeeded: 40, failed: 10, elapsed: 100)
        XCTAssertEqual(try XCTUnwrap(p.secondsRemaining), 100, accuracy: 0.001)
    }

    func testTimeLeftForOneLargeFileUsesItsOwnProgress() throws {
        let p = progress(total: 1, inFlightWork: 0.25, elapsed: 60)
        XCTAssertEqual(try XCTUnwrap(p.secondsRemaining), 180, accuracy: 0.001)
    }

    func testNoTimeLeftUntilEnoughFilesHaveFinished() {
        XCTAssertNil(progress(total: 1000, succeeded: 2, elapsed: 60).secondsRemaining)
        XCTAssertNotNil(progress(total: 1000, succeeded: 3, elapsed: 60).secondsRemaining)
    }

    func testNoTimeLeftInTheFirstSeconds() {
        XCTAssertNil(progress(total: 1000, succeeded: 50, elapsed: 9).secondsRemaining)
    }

    func testNoTimeLeftBeforeAnyProgress() {
        XCTAssertNil(progress(total: 1, elapsed: 120).secondsRemaining)
    }

    func testNoTimeLeftOnceComplete() {
        XCTAssertNil(progress(total: 10, succeeded: 10, elapsed: 120).secondsRemaining)
    }
}

final class TimeLeftTests: XCTestCase {
    func testUnderAMinute() {
        XCTAssertEqual(TimeLeft.text(seconds: 0), "less than a minute left")
        XCTAssertEqual(TimeLeft.text(seconds: 59), "less than a minute left")
    }

    func testMinutesAreRounded() {
        XCTAssertEqual(TimeLeft.text(seconds: 60), "about 1 min left")
        XCTAssertEqual(TimeLeft.text(seconds: 12 * 60 + 20), "about 12 min left")
        XCTAssertEqual(TimeLeft.text(seconds: 12 * 60 + 40), "about 13 min left")
    }

    func testHoursAndMinutes() {
        XCTAssertEqual(TimeLeft.text(seconds: 59 * 60 + 45), "about 1 hr left")
        XCTAssertEqual(TimeLeft.text(seconds: 2 * 3600), "about 2 hr left")
        XCTAssertEqual(TimeLeft.text(seconds: 2 * 3600 + 5 * 60), "about 2 hr 5 min left")
    }
}

final class ActiveStopwatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testCountsTimeSinceStart() {
        let watch = ActiveStopwatch(startedAt: start)
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(30)), 30)
    }

    func testTimeWhilePausedIsNotCounted() {
        var watch = ActiveStopwatch(startedAt: start)
        watch.pause(at: start.addingTimeInterval(30))
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(500)), 30)
        watch.resume(at: start.addingTimeInterval(600))
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(620)), 50)
    }

    func testPausingTwiceKeepsTheFirstPause() {
        var watch = ActiveStopwatch(startedAt: start)
        watch.pause(at: start.addingTimeInterval(10))
        watch.pause(at: start.addingTimeInterval(40))
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(100)), 10)
    }

    func testResumeWithoutPauseChangesNothing() {
        var watch = ActiveStopwatch(startedAt: start)
        watch.resume(at: start.addingTimeInterval(40))
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(100)), 100)
    }

    func testCanStartPaused() {
        var watch = ActiveStopwatch(startedAt: start, paused: true)
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(100)), 0)
        watch.resume(at: start.addingTimeInterval(100))
        XCTAssertEqual(watch.elapsed(at: start.addingTimeInterval(105)), 5)
    }
}
