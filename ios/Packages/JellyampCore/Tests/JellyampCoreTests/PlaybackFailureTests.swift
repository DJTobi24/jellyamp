import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import JellyampCore

final class PlaybackFailureTests: XCTestCase {
    override func tearDown() {
        CoreStrings.current = CoreStrings()
        super.tearDown()
    }

    func testHTTPStatusMapping() {
        XCTAssertNil(PlaybackFailure(httpStatus: 200))
        XCTAssertNil(PlaybackFailure(httpStatus: 206))
        XCTAssertEqual(PlaybackFailure(httpStatus: 401), .unauthorized)
        XCTAssertEqual(PlaybackFailure(httpStatus: 404), .notFound)
        XCTAssertEqual(PlaybackFailure(httpStatus: 410), .notFound)
        // 403 is a permission, not an expired sign-in: do not tell the user
        // to sign in again.
        XCTAssertEqual(PlaybackFailure(httpStatus: 403), .serverError(403))
        XCTAssertEqual(PlaybackFailure(httpStatus: 503), .serverError(503))
    }

    func testErrorMapping() {
        XCTAssertEqual(PlaybackFailure(URLError(.timedOut)), .serverUnreachable)
        XCTAssertEqual(PlaybackFailure(URLError(.notConnectedToInternet)), .serverUnreachable)
        XCTAssertEqual(PlaybackFailure(PlaybackFailure.unsupportedFormat), .unsupportedFormat)
        XCTAssertEqual(PlaybackFailure(CocoaError(.fileReadNoSuchFile)), .unknown)
    }

    func testEveryFailureHasItsOwnLocalizedMessage() {
        let all: [PlaybackFailure] = [
            .unauthorized, .notFound, .serverUnreachable, .serverError(500), .unsupportedFormat, .audioOutputUnavailable, .unknown,
        ]
        XCTAssertEqual(Set(all.map(\.message)).count, all.count)
        XCTAssertTrue(PlaybackFailure.serverError(503).message.contains("503"))

        var german = CoreStrings()
        german.playbackNotFound = "Weg"
        german.playbackServerError = { "Fehler \($0)" }
        CoreStrings.current = german
        XCTAssertEqual(PlaybackFailure.notFound.message, "Weg")
        XCTAssertEqual(PlaybackFailure.serverError(500).message, "Fehler 500")
    }

    func testPolicyDoesNotSkipWhenEveryTrackWouldFail() {
        var policy = TrackFailurePolicy(maxConsecutiveFailures: 3)
        XCTAssertEqual(policy.record(.unauthorized), .giveUp)
        XCTAssertEqual(policy.record(.audioOutputUnavailable), .giveUp)
        XCTAssertEqual(policy.record(.notFound), .skipToNext)
        XCTAssertEqual(policy.record(.unsupportedFormat), .skipToNext)
        XCTAssertEqual(policy.record(.serverUnreachable), .giveUp)
        XCTAssertEqual(policy.consecutiveFailures, 0)
    }
}

final class AudioPayloadTests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testErrorDocumentsAreNotAudio() {
        XCTAssertFalse(AudioPayload.isPlausible(head: Data()))
        XCTAssertFalse(AudioPayload.isPlausible(head: data("<!DOCTYPE html><html><head><title>Sign in</title>")))
        XCTAssertFalse(AudioPayload.isPlausible(head: data("\r\n  <html lang=\"en\">")))
        XCTAssertFalse(AudioPayload.isPlausible(head: Data([0xEF, 0xBB, 0xBF]) + data("<?xml version=\"1.0\"?>")))
        XCTAssertFalse(AudioPayload.isPlausible(head: data("{\"title\":\"Unauthorized\",\"status\":401}")))
    }

    func testContentTypeOfAnErrorDocumentIsEnough() {
        let head = data("Error processing request.")
        XCTAssertTrue(AudioPayload.isPlausible(head: head))
        XCTAssertFalse(AudioPayload.isPlausible(head: head, contentType: "text/html; charset=utf-8"))
        XCTAssertFalse(AudioPayload.isPlausible(head: head, contentType: "Application/JSON"))
        XCTAssertTrue(AudioPayload.isPlausible(head: head, contentType: "application/octet-stream"))
        XCTAssertTrue(AudioPayload.isPlausible(head: head, contentType: ""))
    }

    func testAudioPasses() {
        let heads: [Data] = [
            data("ID3") + Data([4, 0, 0, 0, 0, 0x1F, 0x76]),
            Data([0xFF, 0xFB, 0x90, 0x64]),
            data("fLaC") + Data([0, 0, 0, 34]),
            Data([0, 0, 0, 0x20]) + data("ftypM4A "),
            data("OggS") + Data([0, 2]),
            data("RIFF") + Data([0x24, 0, 0, 0]) + data("WAVEfmt "),
            // Unknown, but binary: the decoder decides.
            Data(repeating: 7, count: 16),
            data("<") + Data([0x00, 0x91, 0xFE, 0x3C, 0x10]),
        ]
        for head in heads {
            XCTAssertTrue(AudioPayload.isPlausible(head: head, contentType: "audio/mpeg"), "\(Array(head))")
        }
    }

    /// The head may be cut in the middle of a multi-byte character.
    func testMarkupWithNonASCIIText() {
        let page = data("<html><title>Anmeldung für Müller &amp; Söhne — öffnen</title><body>…")
        XCTAssertFalse(AudioPayload.isPlausible(head: page.prefix(AudioPayload.headLength)))
    }
}
