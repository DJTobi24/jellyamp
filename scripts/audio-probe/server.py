#!/usr/bin/env python3
"""Serves the audio fixtures the way Jellyfin 12 serves music.

GET /Items/<file>/File
  * 401 with an empty body unless the token comes as `ApiKey=` or in an
    `Authorization: MediaBrowser ... Token="..."` header (Jellyfin 12 ignores
    the old `api_key=`);
  * 206 for Range requests, HEAD is 405, no ETag.
Fault injection, as a path prefix instead of /Items/:
  /slow/   about 64 KiB per second         /cut/    drops the connection after 40 %
  /norange/ ignores Range (200)            /html/   200 with an HTML error page
  /e500/ /e404/                            /hang/   accepts and never answers
"""
import http.server, os, re, sys, time, urllib.parse

ROOT, PORT, TOKEN = sys.argv[1], int(sys.argv[2]), "probe-token"
TYPES = {".mp3": "audio/mpeg", ".flac": "audio/flac", ".m4a": "audio/mp4", ".aac": "audio/aac",
         ".wav": "audio/wav", ".aiff": "audio/aiff", ".ogg": "audio/ogg"}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    cuts = {}

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        self.send_response(405)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        mode, name = url.path.strip("/").split("/")[:2]
        if mode == "hang":
            time.sleep(60)
            return
        if mode == "e500":
            return self.reply(500, b"Error processing request.")
        if mode == "e404":
            return self.reply(404)
        header = self.headers.get("Authorization", "")
        if query.get("ApiKey") != [TOKEN] and f'Token="{TOKEN}"' not in header:
            return self.reply(401)
        if mode == "html":
            return self.reply(200, b"<html><body>Bad gateway</body></html>" * 40, [("Content-Type", "text/html")])
        path = os.path.join(ROOT, os.path.basename(name))
        if not os.path.isfile(path):
            return self.reply(404)
        data = open(path, "rb").read()
        start, end, status = 0, len(data) - 1, 200
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if match and mode != "norange":
            start = int(match[1])
            end = min(int(match[2] or end), end)
            if start >= len(data):
                return self.reply(416, headers=[("Content-Range", f"bytes */{len(data)}")])
            status = 206
        body = data[start:end + 1]
        self.send_response(status)
        self.send_header("Content-Type", TYPES.get(os.path.splitext(path)[1], "application/octet-stream"))
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Accept-Ranges", "bytes")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        self.end_headers()
        try:
            if mode == "slow":
                for offset in range(0, len(body), 8192):
                    self.wfile.write(body[offset:offset + 8192])
                    self.wfile.flush()
                    time.sleep(0.125)
            elif mode == "cut" and Handler.cuts.setdefault(url.query + name, 0) < 2:
                Handler.cuts[url.query + name] += 1
                self.wfile.write(body[:max(1, len(body) * 2 // 5)])
                self.wfile.flush()
                self.close_connection = True
            else:
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *args):
        pass


Server(("127.0.0.1", PORT), Handler).serve_forever()
