#!/bin/bash
# Test for entrypoint.sh. No network, no root: the data folder, config.json, server
# program and comskip_resume helper are pointed at a temporary folder through the
# entrypoint's test-only ENTRYPOINT_TEST_* variables. Fails unless:
#   the five data folders are created and config.json is created as {} when missing;
#   SNAPPIER_API_TOKEN is written as api_token with the other keys, their order and the
#   file's permissions kept; a config already holding it is not rewritten (same inode
#   and mtime); an empty config becomes {"api_token": ...}; a broken or non-object config
#   is left byte for byte and the server still starts; the token never appears in output;
#   noisy server lines are dropped on stdout and stderr and other lines kept (also after
#   the filters are sent TERM); if a filter's grep is killed outright, the server still
#   writes far more than a pipe holds without blocking;
#   the server is exec'd (same process id) from its folder with the required arguments
#   plus the entrypoint's own, with TZ and the heap settings in its environment;
#   the comskip_resume helper runs in the background without holding up the start;
#   the experimental stitcher is silent and does not run unless STITCH_RECORDINGS is true, and then
#   is announced as unsupported and started in the background with the data folder;
#   every line the entrypoint prints itself fits the start-up block layout (rule, section
#   title, indented line), and the block ends with "Starting Snappier Server <version>";
#   the address block follows HOST_IP, HOST_PORT and PUBLIC_BASE_URL;
#   a missing server program gives exit 1.
#
# Usage: entrypoint.test.sh [path to entrypoint.sh]

set -uo pipefail
EP="${1:-/usr/local/bin/entrypoint.sh}"
W="$(mktemp -d)"
cleanup(){ [[ -s "$W/helper.pid" ]] && kill "$(cat "$W/helper.pid")" 2>/dev/null; rm -rf "$W"; }
trap cleanup EXIT
fail(){ echo "entrypoint test FAILED: $*" >&2; exit 1; }

TOKEN="tok-Zq81-SECRET-do-not-print"
D="$W/data"; CFG="$D/config.json"; SRVDIR="$W/opt/SnappierServer"; SRV="$SRVDIR/snappier-server-cli"
mkdir -p "$D" "$SRVDIR"

# Fake server: writes its pid, folder, arguments and environment to files, then prints
# noisy and normal lines on stdout and stderr. In "kill-filters" mode it first sends
# TERM to its children and grandchildren (the output filters and their grep) and then prints.
cat > "$SRV" <<'EOF'
#!/bin/bash
R="${FAKE_DIR:?}"
[[ -n "${LIVE_JOIN_SELFTEST:-}" ]] && exit "${FAKE_SELFTEST:-1}"
echo "${PKG_EXECPATH:-}" > "$R/server.pkg"
echo "$$" > "$R/server.pid"; pwd > "$R/server.cwd"
printf '%s\n' "$@" > "$R/server.args"
printf 'TZ=%s\nPKG_NODE_OPTIONS=%s\nNODE_OPTIONS=%s\nUV_V8_OPTIONS=%s\n' \
  "${TZ:-}" "${PKG_NODE_OPTIONS:-}" "${NODE_OPTIONS:-}" "${UV_V8_OPTIONS:-}" > "$R/server.env"
if [[ "${FAKE_MODE:-}" == kill-filters ]]; then
  for c in $(pgrep -P $$); do pkill -TERM -P "$c"; kill -TERM "$c"; done 2>/dev/null; sleep 0.3
fi
if [[ "${FAKE_MODE:-}" == kill-grep ]]; then
  # SIGKILL (cannot be ignored) the filters' grep, then write ~2 MB to each stream:
  # far more than a pipe holds, so this blocks forever unless something keeps reading.
  # The writes must also succeed: a filter that died would give SIGPIPE/EPIPE instead.
  k=0; for c in $(pgrep -P $$); do pkill -KILL -P "$c" -x grep && k=$((k + 1)); done 2>/dev/null; sleep 0.3
  head -c 2000000 /dev/zero | tr '\0' 'x' | fold -w 100; a=${PIPESTATUS[2]}
  head -c 2000000 /dev/zero | tr '\0' 'y' | fold -w 100 >&2; b=${PIPESTATUS[2]}
  echo "killed=$k out=$a err=$b" > "$R/server.finished"
fi
echo "FAKE normal stdout line 1"
echo "127.0.0.1 - GET /serverStats 200 1.2ms"
echo "[Xtream] Fetching from: http://provider.example/player_api.php"
echo "[Xtream] Loaded 42 live categories"
echo "[Xtream] Mapped 1234 channel URLs"
echo "FAKE [Xtream] Loaded 3 categories (not at line start, kept)"
echo "[Xtream] Loaded the guide (kept, no matching word)"
echo "FAKE normal stderr line" >&2
echo "[Xtream] Fetching from: http://provider.example/x" >&2
echo "GET /serverStats from the dashboard" >&2
printf 'FAKE last line without newline'
EOF
chmod +x "$SRV"
export ENTRYPOINT_TEST_LIVE_SHIM="$W/live_join.js"  # not there: the server starts plainly

# Fake comskip_resume helper: records that it ran and its pid, prints a line, sleeps.
cat > "$W/comskip_resume.sh" <<'EOF'
#!/bin/bash
[[ "${1:-}" == --built-in ]] && exit "${FAKE_BUILT_IN:-1}"
echo "$$" > "${FAKE_DIR:?}/helper.pid"
echo "helper ran"
sleep 2
echo done > "$FAKE_DIR/helper.done"
EOF
chmod +x "$W/comskip_resume.sh"

# Runs the entrypoint (through a bash -c that records its pid and execs it) with stdout
# and stderr captured separately. Waits for both output pipes to close, so the filters
# have written everything. Sets RC and ELAPSED.
run_ep(){
  local start=$SECONDS
  rm -f "$W/server.pid" "$W/server.args" "$W/helper.done"
  ( env FAKE_DIR="$W" ENTRYPOINT_TEST_DATA_DIR="$D" ENTRYPOINT_TEST_CONFIG="$CFG" \
        ENTRYPOINT_TEST_SERVER="${SERVER:-$SRV}" ENTRYPOINT_TEST_COMSKIP="$W/comskip_resume.sh" \
        bash -c 'echo $$ > "$1/ep.pid"; shift; exec bash "$@"' _ "$W" "$EP" "$@" 2>&1 1>&3 3>&- \
      | cat > "$W/err"; exit "${PIPESTATUS[0]}" ) 3>&1 | cat > "$W/out"
  RC=${PIPESTATUS[0]}
  ELAPSED=$((SECONDS - start))
}
no_token(){ ! grep -qF -- "$TOKEN" "$W/out" "$W/err" "$D/logs/comskip_resume.log" 2>/dev/null || fail "$1: the token was printed"; }
ep_lines_ok(){  # every line not from the fake server fits the block: rule, blank, title, indented
  local bad
  # (━ is three bytes; grouping it keeps the pattern right in the C locale, as in the image.)
  bad="$(cat "$W/out" "$W/err" | grep -vE '^((━)+|| [^ ].*|   .*)$' \
         | grep -vE '^(FAKE |\[Xtream\] Loaded the guide)')"
  [[ -z "$bad" ]] || fail "$1: lines outside the start-up block layout: $bad"
}

# 1. Fresh data folder, no token: folders, {} config, server arguments, filter, exec.
TZ=America/New_York SNAPPIER_SERVER_VERSION=9.9.9-1 run_ep --extra "two words"
[[ $RC -eq 0 ]] || fail "first run exited $RC: $(cat "$W/out" "$W/err")"
for f in Recordings Movies TVSeries logs epg; do [[ -d "$D/$f" ]] || fail "folder $f was not created"; done
[[ "$(jq -c . "$CFG")" == "{}" ]] || fail "a missing config.json was not created as {}: $(cat "$CFG")"
expected="$(printf '%s\n' -p 8000 -h 0.0.0.0 --recordings "$D/Recordings" --movies "$D/Movies" \
            --series "$D/TVSeries" --extra "two words")"
[[ "$(cat "$W/server.args")" == "$expected" ]] || fail "server arguments: $(cat "$W/server.args")"
[[ "$(cat "$W/server.pid")" == "$(cat "$W/ep.pid")" ]] || fail "the server was not exec'd (different process id)"
[[ "$(cat "$W/server.cwd")" == "$SRVDIR" ]] || fail "the server did not start in $SRVDIR: $(cat "$W/server.cwd")"
grep -qx 'TZ=America/New_York' "$W/server.env" || fail "TZ not passed on: $(cat "$W/server.env")"
for v in PKG_NODE_OPTIONS NODE_OPTIONS UV_V8_OPTIONS; do
  grep -qx "$v=--max-old-space-size=16384" "$W/server.env" || fail "$v not set: $(cat "$W/server.env")"
done
grep -qE 'Time zone: +America/New_York' "$W/out" || fail "time zone not logged"
grep -qE '^ Starting Snappier Server 9\.9\.9-1$' "$W/out" || fail "closing banner missing or without the version"
[[ "$(grep -n 'Starting Snappier Server' "$W/out" | cut -d: -f1)" -lt "$(grep -n 'FAKE normal stdout line 1' "$W/out" | cut -d: -f1)" ]] \
  || fail "the closing banner is not before the server's output"
grep -q 'FAKE normal stdout line 1' "$W/out" || fail "a normal stdout line was dropped"
grep -q 'FAKE \[Xtream\] Loaded 3 categories' "$W/out" || fail "a line not starting with [Xtream] was dropped"
grep -q '\[Xtream\] Loaded the guide' "$W/out" || fail "an [Xtream] Loaded line without ' categories' was dropped"
grep -q 'FAKE last line without newline' "$W/out" || fail "a last line without a newline was lost"
grep -q 'FAKE normal stderr line' "$W/err" || fail "a normal stderr line was dropped"
grep -qE 'serverStats|Fetching from:|live categories|channel URLs' "$W/out" "$W/err" \
  && fail "a noisy line got through: $(grep -hE 'serverStats|Fetching from:|categories|channel URLs' "$W/out" "$W/err")"
[[ $ELAPSED -lt 2 ]] || fail "the start waited for the comskip helper (${ELAPSED}s)"
for _ in $(seq 40); do [[ -e "$W/helper.done" ]] && break; sleep 0.1; done
[[ -e "$W/helper.done" ]] || fail "the comskip helper did not run"
grep -q 'helper ran' "$D/logs/comskip_resume.log" || fail "the helper's output is not in logs/comskip_resume.log"
grep -qE 'Comskip resume: +on; started' "$W/out" || fail "the comskip helper's start is not logged"
grep -qE 'Beta track|Recording wait' "$W/out" && fail "an older server is described as doing the helpers' work"
ep_lines_ok "first run"

# 1b. REMOVE WHEN STABLE IS 2.0.8-5 OR NEWER: a server that does the helper's work itself. The helper is not started, and the log says why.
export FAKE_BUILT_IN=0 SNAPPIER_SERVER_VERSION=2.0.8-5
SNAPPIER_VERSION=beta run_ep; sleep 0.5
[[ ! -e "$W/helper.done" ]] && ! pgrep -f "$W/comskip_resume.sh" > /dev/null || fail "the comskip helper was started on 2.0.8-5"
grep -qE 'Beta track: +Snappier Server 2\.0\.8-5 now does' "$W/out" || fail "the beta track is not logged"
grep -qE 'Comskip resume: +off; Snappier Server 2\.0\.8-5 finishes' "$W/out" || fail "the log does not say why the helper is off"
grep -qE 'Recording wait: +set by Snappier Server' "$W/out" || fail "the recording wait is not logged"
ep_lines_ok "built in"
SNAPPIER_VERSION=stable SNAPPIER_RECORDING_SILENCE_SECONDS=45 run_ep
grep -q 'Beta track' "$W/out" && fail "the stable track is called beta"
grep -qE 'Recording wait: +45 seconds from .env' "$W/out" || fail "a recording wait from .env is not logged"
unset FAKE_BUILT_IN SNAPPIER_SERVER_VERSION

# 2. Token written into an existing object: other keys, their order and permissions kept.
printf '{"providers":[{"name":"p1","pass":"x"}],"api_token":"old","zeta":{"b":2,"a":1},"n":5}\n' > "$CFG"
chmod 640 "$CFG"
SNAPPIER_API_TOKEN="$TOKEN" run_ep
[[ $RC -eq 0 ]] || fail "token run exited $RC"
[[ "$(jq -c . "$CFG")" == "{\"providers\":[{\"name\":\"p1\",\"pass\":\"x\"}],\"api_token\":\"$TOKEN\",\"zeta\":{\"b\":2,\"a\":1},\"n\":5}" ]] \
  || fail "token not written correctly: $(jq -c . "$CFG")"
[[ "$(stat -c %a "$CFG")" == 640 ]] || fail "config.json permissions changed: $(stat -c %a "$CFG")"
grep -qE 'API token: +written' "$W/out" || fail "token write not logged"
no_token "token write"
compgen -G "$D/.config.json.*" > /dev/null && fail "a temporary config file was left behind"

# 2b. A missing api_token key is appended at the end.
printf '{"a":1,"b":[2]}' > "$CFG"
SNAPPIER_API_TOKEN="$TOKEN" run_ep
[[ "$(jq -c . "$CFG")" == "{\"a\":1,\"b\":[2],\"api_token\":\"$TOKEN\"}" ]] || fail "token not added: $(jq -c . "$CFG")"

# 3. Token already set: the file is not rewritten (same inode and mtime).
touch -d '2020-01-02 03:04:05' "$CFG"
before="$(stat -c '%i %Y' "$CFG")"
SNAPPIER_API_TOKEN="$TOKEN" run_ep
[[ "$(stat -c '%i %Y' "$CFG")" == "$before" ]] || fail "a config already holding the token was rewritten"
grep -q 'already set' "$W/out" || fail "'already set' not logged"
no_token "token already set"

# 4. Empty (whitespace only) config: becomes {"api_token": ...}.
printf '  \n\t\n' > "$CFG"
SNAPPIER_API_TOKEN="$TOKEN" run_ep
[[ "$(jq -c . "$CFG")" == "{\"api_token\":\"$TOKEN\"}" ]] || fail "empty config: $(cat "$CFG")"

# 5. Broken JSON, an array, and two values: left byte for byte, server still starts.
for bad in '{"providers": [ {"name": "p1"' '[1,2,3]' '{"a":1} {"b":2}' '"just a string"'; do
  printf '%s\n' "$bad" > "$CFG"; cp "$CFG" "$W/cfg.before"
  SNAPPIER_API_TOKEN="$TOKEN" run_ep
  cmp -s "$CFG" "$W/cfg.before" || fail "a config that is not one JSON object was changed: $bad"
  [[ $RC -eq 0 && -s "$W/server.args" ]] || fail "the run did not continue after a broken config (exit $RC)"
  grep -q 'WARNING: .*not a JSON object' "$W/out" || fail "no warning for a broken config"
  no_token "broken config"
  ep_lines_ok "broken config"
done

# 6. Unknown time zone: a warning, and TZ still passed on.
echo '{}' > "$CFG"
TZ=Nowhere/Bogus run_ep
grep -q "WARNING: unknown time zone 'Nowhere/Bogus'" "$W/out" || fail "no warning for an unknown time zone"
grep -qx 'TZ=Nowhere/Bogus' "$W/server.env" || fail "unknown TZ not passed on"
( unset TZ; run_ep ); grep -qx 'TZ=UTC' "$W/server.env" || fail "TZ does not default to UTC"

# 7. Filters keep working after being sent TERM (they must never stall the server).
FAKE_MODE=kill-filters run_ep
[[ $RC -eq 0 ]] || fail "server failed after its filters were sent TERM"
if ! grep -q 'FAKE normal stdout line 1' "$W/out" || ! grep -q 'FAKE normal stderr line' "$W/err"; then
  fail "output was lost after the filters were sent TERM"
fi
grep -qE 'serverStats|Fetching from:' "$W/out" "$W/err" && fail "noise got through after TERM"

# 7b. A filter's grep killed outright: cat keeps draining, the server never blocks.
rm -f "$W/server.finished"
FAKE_MODE=kill-grep timeout 30 bash -c "$(declare -f run_ep); $(printf 'W=%q D=%q CFG=%q SRV=%q EP=%q' "$W" "$D" "$CFG" "$SRV" "$EP"); run_ep"
[[ -e "$W/server.finished" ]] || fail "the server blocked after a filter's grep was killed"
[[ "$(cat "$W/server.finished")" == "killed=2 out=0 err=0" ]] \
  || fail "after killing the filters' grep the server's writes failed: $(cat "$W/server.finished")"

# 7c. Address block.
addr(){ grep -F 'Dashboard and app address:' "$W/out"; }
run_ep
grep -qF 'http://127.0.0.1:8000' <<< "$(addr)" || fail "address with HOST_IP empty: $(addr)"
grep -q 'NOTE: the server can be reached only from this machine' "$W/out" || fail "no localhost note"
grep -q 'WARNING' "$W/out" && fail "the localhost note must not be a warning"
HOST_IP=192.168.1.50 HOST_PORT=8123 run_ep
grep -qF 'http://192.168.1.50:8123' <<< "$(addr)" || fail "address with a LAN IP: $(addr)"
grep -q 'NOTE' "$W/out" && fail "a NOTE was printed for a LAN IP"
HOST_IP=0.0.0.0 run_ep
grep -qF "http://<this machine's IP>:8000" <<< "$(addr)" || fail "address with 0.0.0.0: $(addr)"
grep -q 'open on every address' "$W/out" || fail "no note for 0.0.0.0"
HOST_IP=localhost PUBLIC_BASE_URL=http://192.168.1.50:8000 run_ep
grep -qF 'http://127.0.0.1:8000' <<< "$(addr)" || fail "address with localhost: $(addr)"
grep -qF 'Address the app is given (PUBLIC_BASE_URL): http://192.168.1.50:8000' "$W/out" || fail "PUBLIC_BASE_URL not shown"
SNAPPIER_API_TOKEN="$TOKEN" HOST_IP=10.0.0.2 run_ep
no_token "address block"
ep_lines_ok "address block"

# 9. The experimental recording stitcher: off by default, and when on it is announced, started in the
# background with the data folder, and never holds up the start.
cat > "$W/stitch.sh" <<'EOF'
#!/bin/bash
echo "$*" > "${FAKE_DIR:?}/stitch.args"
echo "fake stitch output"
sleep 1
EOF
export ENTRYPOINT_TEST_STITCH="$W/stitch.sh"
rm -f "$W/stitch.args"; echo '{}' > "$CFG"
run_ep
sleep 0.5
grep -qi 'stitcher' "$W/out" "$W/err" && fail "the stitcher was mentioned although STITCH_RECORDINGS is not set"
[[ ! -e "$W/stitch.args" ]] || fail "the stitcher ran although STITCH_RECORDINGS is not set"
STITCH_RECORDINGS=false run_ep; sleep 0.5
[[ ! -e "$W/stitch.args" ]] || fail "the stitcher ran with STITCH_RECORDINGS=false"
ep_lines_ok "stitcher off"
STITCH_RECORDINGS=true run_ep
[[ $ELAPSED -lt 2 ]] || fail "the start waited for the stitcher (${ELAPSED}s)"
grep -q 'NOT PART OF SNAPPIER SERVER' "$W/out" || fail "the stitcher's warning is missing"
grep -q 'NOT SUPPORTED by Snappy Code' "$W/out" || fail "the warning does not identify the unsupported helper"
grep -q 'DELETES source pieces' "$W/out" || fail "the warning does not disclose source-file deletion"
grep -q 'gaps and jumps' "$W/out" || fail "the warning does not disclose missing footage"
grep -q 'CAN CORRUPT FILES OR DESTROY RECORDINGS, EVEN WHEN CHECKS PASS.' "$W/out" || fail "the warning does not disclose corruption and loss"
grep -q 'Keep independent backups.' "$W/out" || fail "the warning does not require independent backups"
grep -qi 'does not know about' "$W/out" && fail "the warning makes an unsupported claim about developer awareness"
grep -qE 'Stitcher: +started' "$W/out" || fail "the stitcher's start is not logged"
for _ in $(seq 30); do [[ -e "$W/stitch.args" ]] && break; sleep 0.1; done
[[ "$(cat "$W/stitch.args" 2>/dev/null)" == "--dir $D/Recordings --config $CFG" ]] || fail "the stitcher's arguments: $(cat "$W/stitch.args" 2>/dev/null)"
sleep 1.5
grep -q 'fake stitch output' "$D/logs/stitch.log" || fail "the stitcher's output is not in logs/stitch.log"
grep -q 'fake stitch output' "$W/out" || fail "the stitcher's output does not reach the container log"
sed -i '/^fake stitch output$/d' "$W/out"; ep_lines_ok "stitcher on"
unset ENTRYPOINT_TEST_STITCH

# 10. REMOVE WHEN FIXED: the live TV shim is used only when its own check passes, and passed first, before the server's arguments.
echo '{}' > "$CFG"; : > "$W/live_join.js"
FAKE_SELFTEST=1 run_ep
[[ "$(head -n1 "$W/server.args")" == -p && -z "$(cat "$W/server.pkg")" ]] || fail "live shim: used although its check failed"
grep -qE 'Live TV helper: +off' "$W/out" || fail "live shim: not logged as off"
export FAKE_SELFTEST=0; run_ep; unset FAKE_SELFTEST
[[ "$(sed -n 1p "$W/server.args")" == "$W/live_join.js" && "$(sed -n 2p "$W/server.args")" == -p ]] || fail "live shim: arguments $(paste -sd' ' "$W/server.args")"
[[ "$(cat "$W/server.pkg")" == "$(readlink -f "$SRV")" ]] || fail "live shim: PKG_EXECPATH is '$(cat "$W/server.pkg")'"
grep -qE 'Live TV helper: +on; temporary' "$W/out" || fail "live shim: not logged as on"
ep_lines_ok "live shim"
rm -f "$W/live_join.js"

# 8. Missing server program: exit 1, an error, every line in the block layout.
SERVER="$SRVDIR/not-there" run_ep
[[ $RC -eq 1 ]] || fail "missing server program: expected exit 1, got $RC"
grep -q 'ERROR' "$W/out" || fail "missing server program: no error logged"
ep_lines_ok "missing server program"
[[ ! -e "$W/server.args" ]] || fail "missing server program: something was started"

echo "entrypoint test passed: folders, config.json and token (kept keys, no rewrite, empty, broken left alone, never printed), log filter on stdout and stderr (survives TERM and a killed grep), start-up block and address, exec with required arguments, TZ and heap, background helper, missing server"
