import AudioToolbox
import AVFoundation
import Foundation
import JellyampCore

// Plays every fixture through the app's decoder and a real AVAudioEngine and
// checks what comes out: 440 Hz on the left, 660 Hz on the right, 3 seconds.

let base = CommandLine.arguments[1]
let fixtures = URL(fileURLWithPath: CommandLine.arguments[2])
let authorization = ["Authorization": "MediaBrowser Client=\"probe\", Token=\"probe-token\""]
let hints: [String: AudioFileTypeID] = [
    "mp3": kAudioFileMP3Type, "aac": kAudioFileAAC_ADTSType, "m4a": kAudioFileM4AType,
    "flac": kAudioFileFLACType, "wav": kAudioFileWAVEType, "aiff": kAudioFileAIFFType,
]
var failures = 0

func report(_ label: String, _ ok: Bool, _ detail: String) {
    if !ok { failures += 1 }
    print("\(ok ? "ok  " : "FAIL") \(label.padding(toLength: 44, withPad: " ", startingAt: 0)) \(detail)")
}

func remote(_ file: String, mode: String = "Items", query: String = "") -> StreamingAudioSource.Input {
    .original(URL(string: "\(base)/\(mode)/\(file)/File\(query)")!, headers: query.isEmpty ? authorization : [:])
}

final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEnd: StreamingAudioSource.End?
    private var storedDry = 0
    var end: StreamingAudioSource.End? { get { lock.withLock { storedEnd } } set { lock.withLock { storedEnd = newValue } } }
    var dry: Int { lock.withLock { storedDry } }
    func ranDry() { lock.withLock { storedDry += 1 } }
}

/// - Parameter expected: audible seconds; the pitch must be right too.
func plays(_ label: String, _ input: StreamingAudioSource.Input, file: String, start: TimeInterval = 0, expected: Double = 3,
           tolerance: Double = 0.12, right: Double = 660, hint: AudioFileTypeID? = nil) async {
    let began = Date()
    let result = await StreamingAudioSource.open(input, startTime: start, duration: 3,
                                                 fileTypeHint: hint ?? hints[(file as NSString).pathExtension] ?? 0, outputFormat: Rig.format)
    let opened = Date().timeIntervalSince(began)
    guard case .success(let source) = result else {
        report(label, false, "did not open after \(String(format: "%.2f", opened)) s: \(result)")
        return
    }
    let rig = try! Rig()
    let outcome = Outcome()
    source.beginScheduling(
        on: rig.node,
        onStarving: { dry in
            if dry { outcome.ranDry(); rig.node.pause() } else { rig.node.play() }
        },
        onEnd: { outcome.end = $0 })
    try? rig.render(atMost: 15) { outcome.end != nil }
    source.stop()
    rig.stop()
    let heard = Measurement(rig)
    let ok = outcome.end == .finished && abs(heard.audibleSeconds - expected) < tolerance
        && abs(heard.leftHz - 440) < 2 && abs(heard.rightHz - right) < 2
    report(label, ok, "opened in \(String(format: "%.2f", opened)) s, \(heard.text), dry \(outcome.dry)x, \(outcome.end.map { "\($0)" } ?? "NO END")")
}

func refuses(_ label: String, _ input: StreamingAudioSource.Input, with expected: PlaybackFailure, within seconds: Double,
             hint: AudioFileTypeID = kAudioFileMP3Type) async {
    let began = Date()
    let result = await StreamingAudioSource.open(input, duration: 3, fileTypeHint: hint, outputFormat: Rig.format)
    let took = Date().timeIntervalSince(began)
    if case .failure(let failure) = result {
        report(label, failure == expected && took < seconds, "\(failure) after \(String(format: "%.2f", took)) s")
    } else {
        report(label, false, "opened")
        if case .success(let source) = result { source.stop() }
    }
}

setvbuf(stdout, nil, _IONBF, 0)
StreamingAudioSource.playedCallback = .dataRendered

print("— while streaming")
let streamable = ["mp3_cbr.mp3", "mp3_vbr.mp3", "flac16.flac", "flac24_96.flac", "flac_cover.flac", "alac_fast.m4a",
                  "aac_fast.m4a", "aac_adts.aac", "wav16.wav", "aiff16.aiff"]
for file in streamable {
    await plays(file, remote(file), file: file)
    await plays("\(file) from 1.5 s", remote(file), file: file, start: 1.5, expected: 1.5, tolerance: 0.3)
}
await plays("mp3_mono.mp3 (both sides)", remote("mp3_mono.mp3"), file: "mp3_mono.mp3", right: 440)
await plays("wrong container name", remote("flac16.flac"), file: "flac16.flac", hint: kAudioFileMP3Type)

print("— complete files (downloads)")
for file in streamable + ["alac_moov_last.m4a", "aac_moov_last.m4a"] {
    let url = fixtures.appendingPathComponent(file)
    await plays(file, .file(url), file: file)
    await plays("\(file) from 1.5 s", .file(url), file: file, start: 1.5, expected: 1.5, tolerance: 0.15)
}
await plays("mp3_mono.mp3 (both sides)", .file(fixtures.appendingPathComponent("mp3_mono.mp3")), file: "mp3_mono.mp3", right: 440)

print("— difficult servers")
await plays("ApiKey in the URL, no header", remote("mp3_cbr.mp3", query: "?ApiKey=probe-token"), file: "mp3_cbr.mp3")
await plays("connection drops twice", remote("flac24_96.flac", mode: "cut"), file: "flac24_96.flac", tolerance: 0.02)
await plays("slow line (64 KiB/s for 176 KiB/s of WAV)", remote("wav16.wav", mode: "slow"), file: "wav16.wav", tolerance: 0.4)
await plays("server ignores Range", remote("mp3_cbr.mp3", mode: "norange"), file: "mp3_cbr.mp3")
await plays("server ignores Range, from 1.5 s", remote("mp3_cbr.mp3", mode: "norange"), file: "mp3_cbr.mp3", start: 1.5, expected: 1.5, tolerance: 0.3)
await plays("transcode (one body, no ranges)",
            .transcode(URL(string: "\(base)/norange/mp3_cbr.mp3/File")!, headers: authorization), file: "mp3_cbr.mp3")

print("— refusals: the right reason, quickly")
await refuses("old api_key on Jellyfin 12 (401)", remote("mp3_cbr.mp3", query: "?api_key=probe-token"), with: .unauthorized, within: 1)
await refuses("file is gone (404)", remote("mp3_cbr.mp3", mode: "e404"), with: .notFound, within: 1)
await refuses("server error (500)", remote("mp3_cbr.mp3", mode: "e500"), with: .serverError(500), within: 1)
await refuses("login page instead of audio", remote("mp3_cbr.mp3", mode: "html"), with: .serverUnreachable, within: 1)
await refuses("nobody listening", .original(URL(string: "http://127.0.0.1:9/x")!, headers: [:]), with: .serverUnreachable, within: 12)
// Newer systems may decode Ogg Vorbis; what must not happen is noise.
if case .success(let source) = await StreamingAudioSource.open(remote("vorbis.ogg"), duration: 3, outputFormat: Rig.format) {
    source.stop()
    await plays("Ogg Vorbis (this system decodes it)", remote("vorbis.ogg"), file: "vorbis.ogg")
} else {
    await refuses("Ogg Vorbis (→ transcode)", remote("vorbis.ogg"), with: .unsupportedFormat, within: 2, hint: 0)
}
await refuses("ALAC with its index at the end (→ transcode)", remote("alac_moov_last.m4a"), with: .unsupportedFormat, within: 2)

print(failures == 0 ? "\nall passed" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
