#!/usr/bin/env bash
# Plays the fixtures through the app's real streaming decoder and a real
# AVAudioEngine and measures what comes out. macOS only (Apple's decoders).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
port="${AUDIO_PROBE_PORT:-8917}"
for file in StreamingAudioSource PCMProducer NetworkPCMProducer; do
    cp "$root/ios/Jellyamp/Services/Audio/$file.swift" "$here/Sources/AudioProbe/"
done
swift build --package-path "$here"
python3 "$here/server.py" "$root/ios/JellyampTests/Fixtures" "$port" & server=$!
trap 'kill $server 2>/dev/null || true' EXIT
# Python's server looks up its own host name before it listens, which can take
# half a minute on a fresh Mac. Without this wait the first tracks time out.
started=$SECONDS
until curl -s -o /dev/null --noproxy '*' --max-time 2 "http://127.0.0.1:$port/e404/ready"; do
    kill -0 $server
    if (( SECONDS - started > 120 )); then echo "the test server does not answer"; exit 1; fi
    sleep 0.2
done
echo "test server answered after $((SECONDS - started)) s"
"$here/.build/debug/AudioProbe" "http://127.0.0.1:$port" "$root/ios/JellyampTests/Fixtures"
