#!/bin/bash
# [mackid1993/snappier-server] Smoke test of a finished image, run by the build before anything is published.
# Usage: smoke.sh IMAGE [SNAPPIER_VERSION...]   (default: stable beta)
#
# For each version it starts the image as a user would, with an empty data folder and a published port, and
# fails unless
#   - the container downloads, verifies and starts Snappier Server and stays up;
#   - the sign-in page answers with HTTP 200 on the published port, before and after the recordings, the API
#     accepts the token, and the container's own health check passes;
#   - every program the image needs starts, and no program, library or GPU driver in it misses a library;
#   - the server runs as PUID:PGID;
#   - two live recordings made at the same time are written and can be decoded: one of a steady channel, one of
#     a channel that goes silent for 20 seconds again and again. Each must stay in one file;
#   - a recording that ends becomes an .mkv the way a user's does: Snappier Server converts it with this image's
#     FFmpeg, the .mkv plays, the server removes the .ts, and Comskip scans the .mkv to its end;
#   - no Debian package in the image has an update waiting.
# The recording that ends is of Big Buck Bunny, (c) 2008 Blender Foundation, www.bigbuckbunny.org, CC BY 3.0. It is
# downloaded for the test only and is in neither the image nor the repository. If the site does not answer, a
# test pattern takes its place, and the output says so.
# It needs bash, curl and Docker on a Linux host. The test channels come from this same image's FFmpeg.
#
# To see the pause test fail, give the server a limit of 10 seconds:
#   SMOKE_SILENCE=10 smoke.sh IMAGE beta
# SMOKE_RUN_ARGS holds extra "docker run" options for both containers, such as --cpus 1. The build sets neither.

set -u
IMAGE="${1:?usage: smoke.sh IMAGE [SNAPPIER_VERSION...]}"; shift
VERSIONS=("$@"); (( ${#VERSIONS[@]} )) || VERSIONS=(stable beta)
SILENCE_ARGS=()
[[ -z "${SMOKE_SILENCE:-}" ]] || SILENCE_ARGS=(-e "SNAPPIER_RECORDING_SILENCE_SECONDS=$SMOKE_SILENCE")
read -ra RUN_ARGS <<< "${SMOKE_RUN_ARGS:-}"
ID="snappier-smoke-$$"; NET="$ID-net"; SRC="$ID-src"; APP="$ID-app"
TOKEN="smoke$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"

clean(){ docker rm -fv "$SRC" "$APP" >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1; }
hide(){ sed "s/$TOKEN/***/g"; }
fail(){
  trap '' INT TERM
  {
    echo "SMOKE TEST FAILED: $*"
    echo "--- test channels"; docker logs --tail 40 "$SRC" 2>&1
    echo "--- Snappier Server container"; docker logs --tail 150 "$APP" 2>&1
    echo "SMOKE TEST FAILED: $*"
  } | hide >&2
  exit 1
}
trap clean EXIT
trap 'fail "stopped from outside (time limit or canceled run)"' INT TERM

# Everything over HTTP goes through the published port, as a user's browser does.
web(){ curl -s -m 15 --noproxy '*' "$@"; }
# Sets $code. True if the server's sign-in page comes back with a final status of 200.
page(){
  local body
  body="$(web -L --max-redirs 5 -w '\n%{http_code}' "http://$ADDRESS/")"
  code="${body##*$'\n'}"
  [[ "$code" == 200 ]] && grep -qi '<title>[^<]*Snappier Server' <<< "$body" && grep -qi 'type="password"' <<< "$body"
}
running(){ [[ "$(docker inspect -f '{{.State.Running}}' "$APP" 2>/dev/null)" == true ]]; }
schedule(){  # channel name, port of the test channel, how long to record
  local answer start end
  start="$(date -u -d '+3 seconds' +%FT%TZ)"; end="$(date -u -d "+${3:-15 minutes}" +%FT%TZ)"
  answer="$(web -X POST -H "X-API-Token: $TOKEN" -H 'Content-Type: application/json' -d "{\"url\":\"http://$SRC:$2/live/u/p/1.ts\",\"channel_name\":\"$1\",\"programme_name\":\"Test\",\"start_time\":\"$start\",\"end_time\":\"$end\",\"logo\":\"\",\"description\":\"\"}" "http://$ADDRESS/ScheduleRecording")"
  [[ "$answer" == *'"success":true'* ]] || fail "$version: the API did not accept a recording: ${answer:-no answer}"
}
files(){ docker exec "$APP" bash -c 'cd /root/SnappierServer/Recordings && ls | grep "^$1.*\.ts$"' _ "$1"; }
# Pictures in a channel's recording: "packets" counts them, "frames" also decodes them.
pictures(){
  local n
  n="$(docker exec "$APP" bash -c 'cd /root/SnappierServer/Recordings && ffprobe -v error -select_streams v:0 -count_$2 -show_entries stream=nb_read_$2 -of csv=p=0 "$(ls | grep "^$1.*\.ts$" | head -1)" 2>/dev/null | head -1 | tr -dc 0-9' _ "$1" "$2")"
  echo "$(( 10#0$n ))"
}
one_file(){
  local log channel list
  log="$(docker logs "$APP" 2>&1)"
  if [[ "$log" == *'opening a new one'* || "$log" == *'carrying on into part'* ]]; then
    fail "$version: a pause of 20 seconds split a recording"
  fi
  for channel in SmokeSteady SmokePause; do
    list="$(files "$channel")"
    (( $(grep -c . <<< "$list") <= 1 )) || fail "$version: one recording became several files:"$'\n'"$list"
  done
}

command -v curl >/dev/null || fail "curl is missing"
docker network create "$NET" >/dev/null || fail "no Docker network"

updates="$(docker run --rm --entrypoint /bin/bash "$IMAGE" -c 'apt-get -qq -o APT::Update::Error-Mode=any update && apt-get -s upgrade' 2>&1)" \
  || fail "the Debian package lists could not be read: $updates"
grep '^Inst ' <<< "$updates" && fail "Debian packages in the image have updates waiting (listed above); build it again"
echo "Debian packages: all up to date"

# Nothing here is pinned, so an update may leave a program without a library it needs. A GPU driver would show that only
# on a machine with that GPU, so the files are checked and not run.
missing="$(docker run --rm --entrypoint /bin/bash "$IMAGE" -c '
  lacks(){ ldd "$1" 2>/dev/null | sed -n "s|^[[:space:]]*\(.*\) => not found.*|$1 needs \1|p"; }
  for p in bash curl jq unzip minisign tini gosu setsid ffmpeg ffprobe comskip.real; do
    f="$(command -v "$p")" || { echo "$p is not in the image"; continue; }
    lacks "$(readlink -f "$f")"
  done
  drivers="$(find /usr/lib -name "*_drv_video.so" -o -name "libmfx-gen.so.1.2")"
  want="radeonsi_drv_video.so"
  [ "$(dpkg --print-architecture)" != amd64 ] || want="$want iHD_drv_video.so i965_drv_video.so libmfx-gen.so.1.2"
  for d in $want; do case "$drivers" in *"/$d"*) ;; *) echo "GPU driver $d is not in the image" ;; esac; done
  for f in $drivers; do lacks "$f"; done' 2>&1)" \
  || fail "the programs in the image could not be checked: $missing"
[[ -z "$missing" ]] || fail "something the image needs is missing:"$'\n'"$missing"
echo "Programs, libraries and GPU drivers: nothing missing"

# The test channels: 9000 is steady; 9001 sends 20 seconds of video at once, says nothing for 20 seconds with the
# connection open, and goes on with the next 20 seconds of video. Every connection gets its own run of the
# channel. FFmpeg closes its listening socket once a client is in, so the next FFmpeg can take the port while the
# first still serves: the server may look at the address first, or come back, and is let in either way.
docker run -d --name "$SRC" --network "$NET" "${RUN_ARGS[@]}" --entrypoint /bin/bash "$IMAGE" -c '
  cd /tmp || exit 1
  ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=640x360:rate=30 -f lavfi -i sine=sample_rate=48000 -t 160 \
    -c:v libx264 -preset ultrafast -g 30 -c:a aac -f segment -segment_time 20 -segment_format mpegts lump%d.ts || exit 1
  film=lump0.ts
  if curl -fsSL -m 300 --retry 3 -o film.zip https://download.blender.org/peach/bigbuckbunny_movies/BigBuckBunny_320x180.mp4.zip \
     && unzip -q -o film.zip && ffmpeg -nostdin -v error -y -ss 60 -t 120 -i BigBuckBunny_320x180.mp4 -map 0:v:0 -map 0:a:0 -c copy film.ts; then
    film=film.ts; echo "the recording that ends: Big Buck Bunny" >&2
  else
    echo "the recording that ends: a TEST PATTERN, Big Buck Bunny could not be downloaded" >&2
  fi
  film(){ exec ffmpeg -nostdin -v error -re -stream_loop -1 -i "$film" -c copy -flush_packets 1 -f mpegts -listen 1 "http://0.0.0.0:$1/live/u/p/1.ts"; }
  steady(){ exec ffmpeg -nostdin -v error -re -stream_loop -1 -i lump0.ts -c copy -flush_packets 1 -f mpegts -listen 1 "http://0.0.0.0:$1/live/u/p/1.ts"; }
  lumps(){ while :; do for n in 0 1 2 3 4 5 6 7; do cat "lump$n.ts" 2>/dev/null || exit; echo "$(date +%T) port $1: silent for 20 seconds" >&2; sleep 20; done; done; }
  pauses(){ exec ffmpeg -v error -f mpegts -i pipe:0 -c copy -flush_packets 1 -f mpegts -listen 1 "http://0.0.0.0:$1/live/u/p/1.ts" < <(lumps "$1"); }
  listening(){ grep -q ":$(printf %04X "$1") 00000000:0000 0A" /proc/net/tcp; }
  channel(){
    while :; do
      "$1" "$2" & p=$!
      until listening "$2" || ! kill -0 "$p" 2>/dev/null; do sleep 0.05; done
      while listening "$2"; do sleep 0.05; done
      echo "$(date +%T) port $2: a client connected"
    done
  }
  channel steady 9000 & channel pauses 9001 & channel film 9002 & wait' >/dev/null || fail "the test channels did not start"
limit=$(( SECONDS + 600 ))
until docker exec "$SRC" bash -c 'grep -q ":2328 00000000:0000 0A" /proc/net/tcp && grep -q ":2329 00000000:0000 0A" /proc/net/tcp && grep -q ":232A 00000000:0000 0A" /proc/net/tcp' 2>/dev/null; do
  (( SECONDS < limit )) || fail "the test channels were not ready within 10 minutes"
  sleep 1
done
docker logs "$SRC" 2>&1 | grep 'the recording that ends'

for version in "${VERSIONS[@]}"; do
  echo "== $version"
  docker rm -fv "$APP" >/dev/null 2>&1
  docker run -d --name "$APP" --network "$NET" -p 127.0.0.1::8000 "${RUN_ARGS[@]}" "${SILENCE_ARGS[@]}" \
    -e SNAPPIER_VERSION="$version" -e SNAPPIER_API_TOKEN="$TOKEN" -e PUID=1234 -e PGID=1234 -e ENABLE_REMUX=true "$IMAGE" >/dev/null \
    || fail "$version: the container did not start"
  ADDRESS="$(docker port "$APP" 8000/tcp | head -1)"
  [[ "$ADDRESS" == 127.0.0.1:* ]] || fail "$version: port 8000 is not published"

  limit=$(( SECONDS + 300 ))
  until page; do
    running || fail "$version: the container stopped"
    (( SECONDS < limit )) || fail "$version: no sign-in page on the published port within 5 minutes (last HTTP status: $code)"
    sleep 2
  done
  echo "   sign-in page: HTTP $code"

  server="$(docker logs "$APP" 2>&1 | grep -m1 -o 'Starting Snappier Server.*')"
  [[ -n "$server" ]] || fail "$version: the start-up block is missing"
  for program in ffmpeg ffprobe; do
    line="$(docker exec "$APP" "$program" -version 2>&1 | head -1)"
    [[ "$line" == "$program version "* ]] || fail "$version: $program does not start: $line"
  done
  echo "   ${line/ffprobe/FFmpeg and ffprobe}"
  line="$(docker exec "$APP" comskip.real --help 2>&1 | head -1)"
  [[ "$line" == Comskip* ]] || fail "$version: Comskip does not start: $line"
  owner="$(docker exec "$APP" bash -c 'for p in $(pgrep -f "[s]nappier-server-cli"); do stat -c %u:%g /proc/$p; done' | sort -u | tr '\n' ' ')"
  [[ "$owner" == '1234:1234 ' ]] || fail "$version: the server runs as ${owner:-nobody}"

  schedule SmokeSteady 9000
  schedule SmokePause 9001
  schedule SmokeFilm 9002 '50 seconds'
  # 20 seconds of video are 600 pictures, so 1500 in the second recording mean that it carried on after two pauses.
  limit=$(( SECONDS + 180 ))
  while :; do
    running || fail "$version: the container stopped during the recordings"
    one_file
    steady="$(pictures SmokeSteady packets)"; pause="$(pictures SmokePause packets)"
    (( steady >= 900 && pause >= 1500 )) && break
    (( SECONDS < limit )) || fail "$version: the recordings are too short after 3 minutes: $steady of 900 pictures steady, $pause of 1500 with pauses"
    sleep 3
  done
  steady="$(pictures SmokeSteady frames)"; pause="$(pictures SmokePause frames)"
  (( steady >= 850 && pause >= 1450 )) || fail "$version: the recordings do not play: $steady and $pause pictures can be decoded"

  # The recording of the film has ended by now, or is about to: its .mkv must appear and its .ts must go.
  limit=$(( SECONDS + 240 ))
  until film="$(docker exec "$APP" bash -c 'cd /root/SnappierServer/Recordings && ls | grep "^SmokeFilm.*\.mkv$"')" && [[ -z "$(files SmokeFilm)" ]]; do
    running || fail "$version: the container stopped while a recording was converted"
    (( SECONDS < limit )) || fail "$version: a finished recording was not converted: $(docker exec "$APP" bash -c 'ls -l /root/SnappierServer/Recordings; ls /root/SnappierServer/logs' 2>&1)"
    sleep 3
  done
  # Up to 47 seconds at 24 pictures a second, less what the start takes. Every picture is decoded, and so is the sound.
  converted="$(docker exec "$APP" bash -c 'cd /root/SnappierServer/Recordings && ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$1" | tr -dc 0-9' _ "$film")"
  (( 10#0$converted >= 600 )) || fail "$version: only ${converted:-0} pictures of the converted recording can be decoded"
  docker exec "$APP" ffmpeg -nostdin -v error -xerror -i "/root/SnappierServer/Recordings/$film" -map 0:a:0 -f null - \
    || fail "$version: the converted recording has no sound that plays"
  # Comskip exits with 0 (commercials found) or 1 (none found) after a complete scan.
  scan="$(docker exec "$APP" bash -c 'mkdir -p /tmp/scan && comskip --ini="$COMSKIP_INI" --output=/tmp/scan "/root/SnappierServer/Recordings/$1" 2>&1; echo "exit $?"' _ "$film")"
  [[ "$scan" == *$'\nexit '[01] ]] || fail "$version: Comskip did not finish its scan: $(tail -20 <<< "$scan")"

  limit=$(( SECONDS + 150 ))
  until [[ "$(docker inspect -f '{{.State.Health.Status}}' "$APP")" == healthy ]]; do
    (( SECONDS < limit )) || fail "$version: the health check does not pass"
    sleep 3
  done
  page || fail "$version: the sign-in page does not answer after the recordings (HTTP status: $code)"
  running || fail "$version: the container did not stay up"
  one_file
  echo "   $server: page, API, health check and both recordings are fine (one file each; $steady pictures steady, $pause through 20-second pauses); a finished one became an .mkv of $converted pictures, and Comskip scanned it"
done
echo "smoke test passed: ${VERSIONS[*]}"
