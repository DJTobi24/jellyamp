import Foundation
import Network

/// Serves the audio fixtures like Jellyfin 12 serves music: ranges, and 401
/// without a token in the `Authorization` header or the `ApiKey` query (the
/// old `api_key` is not accepted any more).
final class FixtureServer: @unchecked Sendable {
    static let token = "fixture-token"

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fixture-server", attributes: .concurrent)
    private let directory: URL
    private let lock = NSLock()
    private var requests: [String] = []
    /// "GET /path" of everything that was asked for.
    var log: [String] { lock.withLock { requests } }

    init(directory: URL) throws {
        self.directory = directory
        listener = try NWListener(using: .tcp)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() { listener.cancel() }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, done, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = buffer
            buffer.append(data ?? Data())
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                connection.send(content: self.answer(String(decoding: buffer, as: UTF8.self)),
                                completion: .contentProcessed { _ in connection.cancel() })
            } else if done {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func answer(_ request: String) -> Data {
        let lines = request.components(separatedBy: "\r\n")
        let target = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let components = URLComponents(string: target)
        lock.withLock { requests.append("GET " + (components?.path ?? "")) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let queryToken = components?.queryItems?.first { $0.name == "ApiKey" }?.value
        guard queryToken == Self.token || (headers["authorization"] ?? "").contains("Token=\"\(Self.token)\"") else {
            return response("401 Unauthorized")
        }
        // /Items/<fixture>/File
        let parts = (components?.path ?? "").split(separator: "/").map(String.init)
        guard parts.count == 3, parts[0] == "Items", parts[2] == "File",
              let file = try? Data(contentsOf: directory.appendingPathComponent(parts[1])) else { return response("404 Not Found") }
        guard let range = headers["range"], range.hasPrefix("bytes=") else { return response("200 OK", body: file) }
        let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        guard let start = bounds.first, start < file.count else {
            return response("416 Range Not Satisfiable", extra: "Content-Range: bytes */\(file.count)\r\n")
        }
        let end = min(bounds.count > 1 ? bounds[1] : file.count - 1, file.count - 1)
        return response("206 Partial Content", extra: "Content-Range: bytes \(start)-\(end)/\(file.count)\r\n", body: file.subdata(in: start..<(end + 1)))
    }

    private func response(_ status: String, extra: String = "", body: Data = Data()) -> Data {
        Data("HTTP/1.1 \(status)\r\n\(extra)Content-Type: audio/octet-stream\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }
}
