#!/bin/bash
# [mackid1993/snappier-server] Regression test for the Comskip wrapper's slot
# limit. The server starts one scan per recording file at once; a recording
# split into many parts once started dozens of scans together and took the
# host down. This runs the real wrapper against a stand-in Comskip and fails
# the image build if more than two scans ever run at the same time, if a call
# is lost, if the exit code is not passed through, or if a crashed scan keeps
# its slot.
#
# Usage: comskip-wrapper.test.sh [path to wrapper]   (default /usr/local/bin/comskip)

set -u

WRAPPER="${1:-/usr/local/bin/comskip}"
CALLS=8
MAX=2
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" /tmp/comskip-slots' EXIT

fail() { echo "comskip-wrapper test FAILED: $*" >&2; exit 1; }

# Stand-in Comskip: records how many scans run at once, then exits with the
# code named in the file name (scan-<n>-rc<code>.mkv), like Comskip's 0 or 1.
cat > "$WORK/fake-comskip" <<'EOF'
#!/bin/bash
exec 8>>"$FAKE_DIR/count.lock"
flock 8; n=$(( $(cat "$FAKE_DIR/running" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE_DIR/running"; echo "$n" >> "$FAKE_DIR/peaks"; flock -u 8
sleep 1
flock 8; echo $(( $(cat "$FAKE_DIR/running") - 1 )) > "$FAKE_DIR/running"; flock -u 8
echo "$*" >> "$FAKE_DIR/done"
last="${*: -1}"; rc="${last##*-rc}"; exit "${rc%%.*}"
EOF
chmod +x "$WORK/fake-comskip"

export COMSKIP_REAL="$WORK/fake-comskip" FAKE_DIR="$WORK" METADATA_FIXER_DIR=/nonexistent
rm -rf /tmp/comskip-slots

# 1. A burst of calls never runs more than MAX scans at once, and none is lost.
pids=()
for i in $(seq 1 "$CALLS"); do
  "$WRAPPER" --hwassist "scan-$i-rc$(( i % 2 )).mkv" > "$WORK/out-$i" 2>&1 &
  pids+=("$!")
done
for i in "${!pids[@]}"; do
  wait "${pids[$i]}"; rc=$?
  want=$(( (i + 1) % 2 ))
  [[ $rc -eq $want ]] || fail "call $((i + 1)) exited $rc, expected $want"
done
peak=$(sort -n "$WORK/peaks" | tail -1)
[[ $peak -le $MAX ]] || fail "$peak scans ran at once (limit $MAX)"
[[ $peak -eq $MAX ]] || fail "only $peak scan ran at a time; the burst was not run in parallel"
done_n=$(wc -l < "$WORK/done")
[[ $done_n -eq $CALLS ]] || fail "$done_n of $CALLS scans ran"
grep -q "waiting for a free slot" "$WORK"/out-* || fail "no call reported waiting for a slot"

# 2. A scan that crashes (exit above 1) releases its slot: the next calls
#    still all run.
"$WRAPPER" --hwassist "crash-rc3.mkv" > /dev/null 2>&1; rc=$?
[[ $rc -eq 3 ]] || fail "crashed scan exited $rc, expected 3"
: > "$WORK/done"
for i in 1 2 3; do "$WRAPPER" --hwassist "after-$i-rc0.mkv" > /dev/null 2>&1 & done
wait
[[ $(wc -l < "$WORK/done") -eq 3 ]] || fail "a crashed scan kept its slot"

echo "comskip-wrapper test passed: $CALLS calls, peak $peak at once (limit $MAX), exit codes kept, slots freed after a crash"
