import AudioToolbox
import AVFoundation
import Foundation
import JellyampCore

let base = CommandLine.arguments[1]
let hints: [String: AudioFileTypeID] = ["mp3": kAudioFileMP3Type, "aac": kAudioFileAAC_ADTSType, "m4a": kAudioFileM4AType,
                                        "flac": kAudioFileFLACType, "wav": kAudioFileWAVEType, "aiff": kAudioFileAIFFType]
func probe(_ label: String, file: String, start: TimeInterval = 0, mode: String = "Items", key: String = "ApiKey") async {
    let url = URL(string: "\(base)/\(mode)/\(file)/File?\(key)=probe-token")!
    let began = Date()
    let ext = (file as NSString).pathExtension
    let source = await StreamingAudioSource.make(url: url, startTime: start, duration: 3, fileTypeHint: hints[ext] ?? 0, outputFormat: Rig.format)
    let opened = Date().timeIntervalSince(began)
    guard let source else { print(String(format: "%-34@ OPEN FAILED after %.1f s", label as NSString, opened)); return }
    let rig = try! Rig()
    let ended = NSLock(); var isEnded = false
    source.beginScheduling(on: rig.node) { ended.lock(); isEnded = true; ended.unlock() }
    try? rig.render(seconds: 6) { ended.lock(); defer { ended.unlock() }; return isEnded }
    source.stop(); rig.stop()
    print(String(format: "%-34@ open %.2f s | %@ | ended=%@", label as NSString, opened, Measurement(rig).text, isEnded ? "yes" : "NO"))
}
setvbuf(stdout, nil, _IONBF, 0)
for file in ["mp3_cbr.mp3", "mp3_vbr.mp3", "mp3_mono.mp3", "flac16.flac", "flac24_96.flac", "flac_cover.flac", "alac_fast.m4a",
             "alac_moov_last.m4a", "aac_fast.m4a", "aac_moov_last.m4a", "aac_adts.aac", "wav16.wav", "aiff16.aiff"] {
    await probe(file, file: file)
    await probe("  seek 1.5 s", file: file, start: 1.5)
}
await probe("api_key (Jellyfin 12 -> 401)", file: "mp3_cbr.mp3", key: "api_key")
await probe("HTML error page", file: "mp3_cbr.mp3", mode: "html")
await probe("connection cut", file: "flac24_96.flac", mode: "cut")
