import AudioToolbox
import AVFoundation
import JellyampCore
import JellyfinBackend
import XCTest
@testable import Jellyamp

/// Every audio format through the app's decoder on iOS, from a server that
/// behaves like Jellyfin 12. `scripts/audio-probe` additionally measures the
/// rendered sound on macOS.
@MainActor
final class AudioFormatTests: XCTestCase {
    private var server: FixtureServer!
    private var session: JellyfinSession!
    private var player: AudioEnginePlayer?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!

    private static let hints: [String: AudioFileTypeID] = [
        "mp3": kAudioFileMP3Type, "aac": kAudioFileAAC_ADTSType, "m4a": kAudioFileM4AType,
        "flac": kAudioFileFLACType, "wav": kAudioFileWAVEType, "aiff": kAudioFileAIFFType,
    ]

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil), "fixture \(name) is not in the test bundle")
    }

    override func setUp() async throws {
        server = try FixtureServer(directory: fixture("mp3_cbr.mp3").deletingLastPathComponent())
        session = JellyfinSession(serverURL: try await server.start(), deviceID: "format-tests",
                                  accessToken: FixtureServer.token, userID: "tests")
    }

    override func tearDown() async throws {
        player?.shutdown()
        player = nil
        server.stop()
    }

    private func open(_ name: String, start: TimeInterval = 0, session: JellyfinSession? = nil) async -> Result<StreamingAudioSource, PlaybackFailure> {
        let session = session ?? self.session!
        let result = await StreamingAudioSource.open(
            .original(StreamURLBuilder.url(for: name, request: .directPlay, session: session),
                      headers: ["Authorization": session.authorizationHeader]),
            startTime: start, duration: 3, fileTypeHint: Self.hints[(name as NSString).pathExtension] ?? 0, outputFormat: format)
        if case .success(let source) = result { source.stop() }
        return result
    }

    func testEveryStreamableFormatDecodesFromTheStartAndFromTheMiddle() async throws {
        for name in ["mp3_cbr.mp3", "mp3_vbr.mp3", "mp3_mono.mp3", "flac16.flac", "flac24_96.flac", "flac_cover.flac",
                     "alac_fast.m4a", "aac_fast.m4a", "aac_adts.aac", "wav16.wav", "aiff16.aiff"] {
            for start in [0, 1.5] {
                if case .failure(let failure) = await open(name, start: start) {
                    XCTFail("\(name) from \(start) s: \(failure)")
                }
            }
        }
    }

    func testCompleteFilesDecodeWhereverTheirIndexIs() async throws {
        for name in ["alac_moov_last.m4a", "aac_moov_last.m4a", "flac16.flac", "mp3_vbr.mp3", "wav16.wav"] {
            let result = await StreamingAudioSource.open(.file(try fixture(name)), startTime: 1, duration: 3, outputFormat: format)
            switch result {
            case .success(let source): source.stop()
            case .failure(let failure): XCTFail("\(name): \(failure)")
            }
        }
    }

    func testReasonsArePreciseAndQuick() async throws {
        let began = Date()
        var signedOut = session!
        signedOut.accessToken = "revoked"
        let expected: [(String, JellyfinSession, PlaybackFailure)] = [
            ("mp3_cbr.mp3", signedOut, .unauthorized),
            ("gone.mp3", session, .notFound),
            ("vorbis.ogg", session, .unsupportedFormat),
        ]
        for (name, session, reason) in expected {
            guard case .failure(let failure) = await open(name, session: session) else { XCTFail("\(name) opened"); continue }
            XCTAssertEqual(failure, reason, name)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
    }

    /// The path a tap on a track takes, for a lossless and a lossy file.
    func testThePlayerPlaysFlacAndSaysWhySignedOutDoesNot() async throws {
        try AudioOutput.requireUsable()
        let model = PlayerStateModel()
        func track(_ name: String, codec: String) -> Track {
            Track(id: name, title: name, artistName: "Test", duration: 3, container: (name as NSString).pathExtension, codec: codec, bitrate: 300_000)
        }
        let player = AudioEnginePlayer(session: session, settings: AppSettings(), stateModel: model)
        self.player = player
        player.load(queue: PlayQueue(tracks: [track("flac_cover.flac", codec: "flac"), track("mp3_vbr.mp3", codec: "mp3")]))
        var reached: Set<String> = []
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, reached.count < 2 {
            if model.isPlaying, model.currentTime > 0.5, let id = model.currentTrack?.id { reached.insert(id) }
            if let failure = model.failure { XCTFail("\(model.currentTrack?.id ?? "?"): \(failure)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(reached, ["flac_cover.flac", "mp3_vbr.mp3"], "both tracks play, one after the other")

        var signedOut = session!
        signedOut.accessToken = "revoked"
        let refused = AudioEnginePlayer(session: signedOut, settings: AppSettings(), stateModel: model)
        self.player = refused
        player.shutdown()
        refused.load(queue: PlayQueue(tracks: [track("mp3_cbr.mp3", codec: "mp3"), track("mp3_vbr.mp3", codec: "mp3")]))
        let limit = Date().addingTimeInterval(5)
        while Date() < limit, model.failure == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(model.failure, .unauthorized)
        XCTAssertEqual(model.currentTrack?.id, "mp3_cbr.mp3", "does not skip through the queue")
    }
}
