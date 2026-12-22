#!/bin/bash
# [mackid1993/snappier-server] Smoke test of a finished image, run by the build before anything is published.
# Usage: smoke.sh IMAGE [SNAPPIER_VERSION...]   (default: stable beta)
#
# For each version it starts the image as a user would, with an empty data folder, and fails unless
#   - the container downloads, verifies and starts Snappier Server and stays up without a restart;
#   - the dashboard answers, the API accepts the token, and the container's own health check passes;
#   - the server runs as PUID:PGID, and FFmpeg and Comskip start;
#   - a live recording from a source that pauses for 14 seconds is written, is not split and plays.
# Bash and Docker only. The test source is this same image's FFmpeg.

set -u
IMAGE="$1"; shift
VERSIONS=("$@"); (( ${#VERSIONS[@]} )) || VERSIONS=(stable beta)
ID="snappier-smoke-$$"; NET="$ID-net"; SRC="$ID-src"; APP="$ID-app"
TOKEN="smoke$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
clean(){ docker rm -f "$SRC" "$APP" >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1; }
trap clean EXIT
fail(){
  echo "SMOKE TEST FAILED: $*" >&2
  echo "--- container log" >&2; docker logs "$APP" 2>&1 | tail -60 >&2
  echo "SMOKE TEST FAILED: $*" >&2
  exit 1
}
api(){ docker exec "$APP" curl -s -m 10 "$@"; }

docker network create "$NET" >/dev/null || fail "no Docker network"
# The source: 14 seconds of video at once, then 14 seconds of nothing, and so on. It serves one connection at a
# time and starts again at once when that ends, as the server may look at the address before it records.
docker run -d --name "$SRC" --network "$NET" --entrypoint /bin/bash "$IMAGE" -c '
  cd /tmp; F="ffmpeg.real -nostdin -v error"
  $F -f lavfi -i testsrc2=size=640x360:rate=30 -f lavfi -i sine=sample_rate=48000 -t 14 -c:v libx264 -preset ultrafast -g 30 -c:a aac -f mpegts lump.ts || exit 1
  while :; do
    ffmpeg.real -v error -f mpegts -i pipe:0 -c copy -flush_packets 1 -f mpegts -listen 1 http://0.0.0.0:9000/live/u/p/1.ts < <(while cat lump.ts; do sleep 14; done)
  done' >/dev/null || fail "the test source did not start"

for version in "${VERSIONS[@]}"; do
  echo "== $version"
  docker rm -f "$APP" >/dev/null 2>&1
  docker run -d --name "$APP" --network "$NET" -e SNAPPIER_VERSION="$version" -e SNAPPIER_API_TOKEN="$TOKEN" \
    -e PUID=1234 -e PGID=1234 "$IMAGE" >/dev/null || fail "$version: the container did not start"
  code=""
  for _ in $(seq 90); do
    [[ "$(docker inspect -f '{{.State.Running}}' "$APP")" == true ]] || fail "$version: the container stopped"
    code="$(api -L -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/)"
    [[ "$code" == 200 ]] && break
    sleep 2
  done
  [[ "$code" == 200 ]] || fail "$version: the dashboard did not answer within 3 minutes (${code:-nothing})"
  api -L http://127.0.0.1:8000/ | grep -qi snappier || fail "$version: the dashboard is not Snappier Server's"
  docker logs "$APP" 2>&1 | grep -q 'Starting Snappier Server' || fail "$version: the start-up block is missing"
  docker exec "$APP" bash -c 'ffmpeg.real -hide_banner -version && ffprobe -version' >/dev/null || fail "$version: FFmpeg does not start"
  docker exec "$APP" bash -c '! ldd /usr/local/bin/comskip.real | grep -q "not found"' || fail "$version: Comskip misses a library"
  owner="$(docker exec "$APP" bash -c 'for p in $(pgrep -f "[s]nappier-server-cli"); do stat -c %u:%g /proc/$p; done' | sort -u | tr '\n' ' ')"
  [[ "$owner" == *1234:1234* && "$owner" != *0:0* ]] || fail "$version: the server runs as ${owner:-nobody}"

  start="$(date -u -d '+3 seconds' +%FT%TZ)"; end="$(date -u -d '+10 minutes' +%FT%TZ)"
  answer="$(api -X POST -H "X-API-Token: $TOKEN" -H 'Content-Type: application/json' -d "{\"url\":\"http://$SRC:9000/live/u/p/1.ts\",\"channel_name\":\"Smoke\",\"programme_name\":\"Test\",\"start_time\":\"$start\",\"end_time\":\"$end\",\"logo\":\"\",\"description\":\"\"}" http://127.0.0.1:8000/ScheduleRecording)"
  [[ "$answer" == *'"success":true'* ]] || fail "$version: the API did not accept a recording: $answer"
  sleep 65
  # A first try that found the source busy may leave a part name behind; a pause must never cause one.
  docker logs "$APP" 2>&1 | grep -q 'no data came from the provider' && fail "$version: a pause of the source split the recording"
  pictures="$(docker exec "$APP" bash -c 'cd /root/SnappierServer/Recordings && f="$(ls -S | grep "^Smoke.*\.ts$" | head -1)" && ffprobe -v error -select_streams v:0 -count_packets -show_entries stream=nb_read_packets -of csv=p=0 "$f" | head -1 | tr -dc 0-9')"
  (( ${pictures:-0} >= 900 )) || fail "$version: the recording holds only ${pictures:-0} pictures"
  [[ "$(docker inspect -f '{{.State.Health.Status}}' "$APP")" == healthy ]] || { sleep 60; [[ "$(docker inspect -f '{{.State.Health.Status}}' "$APP")" == healthy ]] || fail "$version: the health check does not pass"; }
  [[ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$APP")" == 'true 0' ]] || fail "$version: the container did not stay up"
  echo "   $(docker logs "$APP" 2>&1 | grep -m1 -o 'Starting Snappier Server.*'): dashboard, API, health check and a recording through pauses are fine ($pictures pictures in one file)"
done
echo "smoke test passed: ${VERSIONS[*]}"
