import XCTest
@testable import JellyampCore

final class InterruptionPolicyTests: XCTestCase {
    func testResumesWhatWasPlaying() {
        var policy = InterruptionPolicy()
        XCTAssertTrue(policy.began(isPlaying: true))
        XCTAssertTrue(policy.ended(shouldResume: true))
        XCTAssertFalse(policy.ended(shouldResume: true), "only once")
    }

    func testStaysPausedWhenItWasPausedOrTheSystemSaysSo() {
        var policy = InterruptionPolicy()
        XCTAssertFalse(policy.began(isPlaying: false), "nothing to pause")
        XCTAssertFalse(policy.ended(shouldResume: true))

        XCTAssertTrue(policy.began(isPlaying: true))
        XCTAssertFalse(policy.ended(shouldResume: false))
        XCTAssertFalse(policy.ended(shouldResume: true))
    }

    /// Siri, and a call on top of it: the second "began" finds the music
    /// already paused by the first.
    func testOverlappingInterruptionsStillResume() {
        var policy = InterruptionPolicy()
        XCTAssertTrue(policy.began(isPlaying: true))
        XCTAssertFalse(policy.began(isPlaying: false))
        XCTAssertTrue(policy.ended(shouldResume: true))
    }

    /// The first interruption never reports its end; the user plays, pauses,
    /// and is interrupted again: that pause must hold.
    func testAnInterruptionWithoutEndDoesNotUndoALaterPause() {
        var policy = InterruptionPolicy()
        XCTAssertTrue(policy.began(isPlaying: true))
        policy.playbackStarted()
        XCTAssertFalse(policy.began(isPlaying: false))
        XCTAssertFalse(policy.ended(shouldResume: true))
    }
}
