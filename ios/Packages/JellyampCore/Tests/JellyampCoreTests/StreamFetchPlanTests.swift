import XCTest
@testable import JellyampCore

final class StreamFetchPlanTests: XCTestCase {
    private func accept206(_ plan: inout StreamFetchPlan, total: Int64) {
        XCTAssertEqual(plan.received(status: 206, contentRange: "bytes 0-9/\(total)", contentLength: 10, contentType: "audio/flac"), .accept)
    }

    func testReadsAFileRangeByRange() {
        var plan = StreamFetchPlan(usesRanges: true, chunkSize: 100)
        XCTAssertEqual(plan.rangeHeader, "bytes=0-99")
        accept206(&plan, total: 150)
        XCTAssertEqual(plan.received(bytes: 100), 0)
        XCTAssertEqual(plan.completed(withError: false), .requestNext)
        XCTAssertEqual(plan.rangeHeader, "bytes=100-199")
        accept206(&plan, total: 150)
        _ = plan.received(bytes: 50)
        XCTAssertEqual(plan.completed(withError: false), .finished)
    }

    func testABrokenConnectionContinuesAtTheByteWhereItBroke() {
        var plan = StreamFetchPlan(usesRanges: true, chunkSize: 100)
        accept206(&plan, total: 100)
        _ = plan.received(bytes: 37)
        XCTAssertEqual(plan.completed(withError: true), .retry(after: 0.5))
        XCTAssertEqual(plan.rangeHeader, "bytes=37-136")
        accept206(&plan, total: 100)
        _ = plan.received(bytes: 63)
        XCTAssertEqual(plan.completed(withError: false), .finished)
    }

    func testARangeThatEndsShortIsContinuedNotTakenForTheEnd() {
        var plan = StreamFetchPlan(usesRanges: true, chunkSize: 100)
        accept206(&plan, total: 100)
        _ = plan.received(bytes: 40)
        XCTAssertEqual(plan.completed(withError: false), .requestNext)
        XCTAssertEqual(plan.rangeHeader, "bytes=40-139")
    }

    func testGivesUpAfterRepeatedFailuresButNotWhileBytesArrive() {
        var plan = StreamFetchPlan(usesRanges: true, chunkSize: 100, maxAttempts: 3)
        accept206(&plan, total: 1000)
        for _ in 0..<5 {
            _ = plan.received(bytes: 10)
            XCTAssertEqual(plan.completed(withError: true), .retry(after: 0.5), "progress resets the count")
        }
        XCTAssertEqual(plan.completed(withError: true), .retry(after: 1))
        XCTAssertEqual(plan.completed(withError: true), .fail(.unreachable))
    }

    func testAServerThatIgnoresRangesIsReadThroughAndDeliveredOnce() {
        var plan = StreamFetchPlan(usesRanges: true, chunkSize: 100)
        XCTAssertEqual(plan.received(status: 200, contentRange: nil, contentLength: 300, contentType: "audio/mpeg"), .accept)
        XCTAssertEqual(plan.received(bytes: 120), 0)
        XCTAssertEqual(plan.completed(withError: true), .retry(after: 0.5))
        // The second body starts over: the first 120 bytes are repeats.
        XCTAssertEqual(plan.received(status: 200, contentRange: nil, contentLength: 300, contentType: "audio/mpeg"), .accept)
        XCTAssertEqual(plan.received(bytes: 100), 100)
        XCTAssertEqual(plan.received(bytes: 100), 20)
        XCTAssertEqual(plan.received(bytes: 100), 0)
        XCTAssertEqual(plan.offset, 300)
        XCTAssertEqual(plan.completed(withError: false), .finished)
    }

    func testStatusesThatAreNotAudio() {
        func action(_ status: Int, type: String? = nil) -> StreamFetchPlan.ResponseAction {
            var plan = StreamFetchPlan(usesRanges: true)
            return plan.received(status: status, contentRange: nil, contentLength: 0, contentType: type)
        }
        XCTAssertEqual(action(401), .fail(.unauthorized))
        XCTAssertEqual(action(403), .fail(.server(status: 403)))
        XCTAssertEqual(action(404), .fail(.notFound))
        XCTAssertEqual(action(500), .fail(.server(status: 500)))
        XCTAssertEqual(action(503), .retry(after: 0.5))
        XCTAssertEqual(action(200, type: "text/html; charset=utf-8"), .fail(.notAudio))
        XCTAssertEqual(action(200, type: "application/octet-stream"), .accept)
    }

    func testPastTheEndMeansFinished() {
        var plan = StreamFetchPlan(usesRanges: true, chunkSize: 100)
        plan.jump(to: 500)
        XCTAssertEqual(plan.rangeHeader, "bytes=500-599")
        XCTAssertEqual(plan.received(status: 416, contentRange: "bytes */480", contentLength: 0, contentType: nil), .accept)
        XCTAssertEqual(plan.completed(withError: false), .finished)
    }

    func testATranscodeEndsWithItsBodyAndCannotBeContinued() {
        var plan = StreamFetchPlan(usesRanges: false)
        XCTAssertNil(plan.rangeHeader)
        XCTAssertEqual(plan.received(status: 200, contentRange: nil, contentLength: -1, contentType: "audio/mpeg"), .accept)
        _ = plan.received(bytes: 5000)
        var broken = plan
        XCTAssertEqual(plan.completed(withError: false), .finished)
        XCTAssertEqual(broken.completed(withError: true), .fail(.unreachable))
    }

    func testUncompressedFilesArePlayedAsTheyAre() {
        for codec in ["pcm_s16le", "pcm_s24le", "pcm_s16be", "PCM_F32LE"] {
            let track = Track(id: "w", title: "w", artistName: "", duration: 3, container: "wav", codec: codec, bitrate: 1_411_200)
            XCTAssertEqual(PlaybackProfile(maxBitrateWifi: nil).request(for: track, network: .wifi), .directPlay, codec)
        }
    }
}
