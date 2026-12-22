import Foundation
import JellyampCore

/// Complete original files, for the rare track that can neither be decoded
/// while it streams nor be transcoded by the server.
final class StreamingAssetCache {
    private let directory: URL

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // Versions before 1.1 stored whatever the server answered in
        // "audio", error pages included; those files are never read again.
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("audio", isDirectory: true))
        directory = caches.appendingPathComponent("originals", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func localFile(for track: Track, remoteURL: URL, headers: [String: String]) async throws -> URL {
        // The decoder picks its parser by the file name extension first.
        let name = track.id + "." + (AudioContainer.canonical(track.container) ?? "audio")
        let destination = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        var request = URLRequest(url: remoteURL)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (temporary, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              !StreamFetchPlan.isDocument(http.value(forHTTPHeaderField: "Content-Type") ?? "") else {
            try? FileManager.default.removeItem(at: temporary)
            throw URLError(.badServerResponse)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }
}
