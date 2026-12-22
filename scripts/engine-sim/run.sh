#!/usr/bin/env bash
# Behavioural simulation of AudioEnginePlayer on Linux (see make.py).
#
#   scripts/engine-sim/run.sh                      # reports go nowhere
#   JELLYFIN_TEST_URL=http://localhost:8096 scripts/engine-sim/run.sh
#                                                  # + checks play counts on a real server
#   SIM_VERBOSE=1 ...                              # print the player's log lines
#
# Most of the time is the build; the scenarios (wall clock) run in parallel.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

python3 "$root/scripts/engine-sim/make.py" "$root" "$out"

env_args=()
[ -n "${JELLYFIN_TEST_URL:-}" ] && env_args+=(-e "JELLYFIN_TEST_URL=$JELLYFIN_TEST_URL")
[ -n "${SIM_VERBOSE:-}" ] && env_args+=(-e "SIM_VERBOSE=1")

# One build, then the scenarios in parallel: they wait on the wall clock and
# need next to no CPU. S17 counts plays on the real server, so it runs alone.
count="$(grep -c 'scenario([0-9]' "$root/scripts/engine-sim/main.swift")"
docker run --rm --network host "${env_args[@]}" \
    -e "SIM_COUNT=$count" -v "$root":/w:ro -v "$out":/s -w /s \
    "${SWIFT_IMAGE:-mirror.gcr.io/library/swift:6.0}" bash -c '
set -uo pipefail
swift build 2>&1 | tail -40 || exit 1
sim="$(swift build --show-bin-path)/Sim"
shards=6
for ((shard = 0; shard < shards; shard++)); do
    list=""
    for ((n = 1; n <= SIM_COUNT; n++)); do
        if ((n != 17 && n % shards == shard)); then list+="$n "; fi
    done
    SIM_SCENARIOS="$list" "$sim" >"/tmp/shard$shard" 2>&1 & pids[shard]=$!
done
failed=0
for ((shard = 0; shard < shards; shard++)); do
    wait "${pids[shard]}" || failed=1
    cat "/tmp/shard$shard"
done
if [ -n "${JELLYFIN_TEST_URL:-}" ]; then SIM_SCENARIOS=17 "$sim" || failed=1; fi
if ((failed)); then echo "engine-sim: FAILED"; else echo "engine-sim: all scenarios passed"; fi
exit $failed'
