#!/bin/bash
# [mackid1993/snappier-server] Regression test for comskip_resume.sh. Fails the image build unless an
# interrupted scan (empty .txt, no .edl) is run again exactly once, finished or never-scanned
# recordings are left alone, and the retried list drops recordings that were deleted. On a server that finishes
# interrupted scans itself (2.0.8-5 and newer) the helper must do nothing. Remove together with the helper.
#
# Usage: comskip-resume.test.sh [path to comskip_resume.sh]

set -u
SCRIPT="${1:-/opt/scripts/comskip_resume.sh}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fail(){ echo "comskip-resume test FAILED: $*" >&2; exit 1; }
mkdir -p "$W/root/SnappierServer/Recordings"
R="$W/root/SnappierServer/Recordings"
echo '{"enable_comskip": true}' > "$W/root/SnappierServer/config.json"
printf '#!/bin/bash\necho "${@: -1}" >> "%s/calls"\nexit 1\n' "$W" > "$W/fake-comskip"; chmod +x "$W/fake-comskip"
old(){ touch -d '10 minutes ago' "$@"; }
: > "$R/cut.mkv";  : > "$R/cut.txt";                     old "$R/cut.mkv"      # interrupted
: > "$R/done.mkv"; echo x > "$R/done.txt"; : > "$R/done.edl"; old "$R/done.mkv"  # finished
: > "$R/never.mkv";                                       old "$R/never.mkv"    # never scanned
: > "$R/gone.mkv"; : > "$R/gone.txt";                     old "$R/gone.mkv"     # interrupted, deleted later
run(){ : > "$W/calls"; sed -e "s#/root/SnappierServer#$W/root/SnappierServer#g" "$SCRIPT" > "$W/s.sh"
       COMSKIP_PATH="$W/fake-comskip" COMSKIP_RESUME_DELAY=0 SNAPPIER_SERVER_VERSION="${FAKE_SERVER_VERSION:-2.0.7-15}" bash "$W/s.sh" > /dev/null 2>&1; }
run
grep -q 'cut.mkv' "$W/calls" || fail "the interrupted recording was not scanned again"
grep -qE 'done.mkv|never.mkv' "$W/calls" && fail "a finished or never-scanned recording was scanned: $(cat "$W/calls")"
rm -f "$R/gone.mkv" "$R/gone.txt"
run
[[ -s "$W/calls" ]] && fail "a recording was retried a second time: $(cat "$W/calls")"
grep -q gone.mkv "$R/.comskip-resume-done" && fail "a deleted recording stayed in the retried list"
grep -q cut.mkv "$R/.comskip-resume-done" || fail "the retried list lost a recording that still exists"
for v in 2.0.8-5 2.0.8-10 2.0.9-1 2.1.0 3.0.0-1; do
  rm -f "$R/.comskip-resume-done"; FAKE_SERVER_VERSION=$v run
  [[ -s "$W/calls" ]] && fail "the helper scanned although Snappier Server $v does it itself"
done
for v in 2.0.7-15 2.0.8-1 2.0.8-4 unknown; do
  rm -f "$R/.comskip-resume-done"; FAKE_SERVER_VERSION=$v run
  grep -q 'cut.mkv' "$W/calls" || fail "the helper did nothing on Snappier Server $v"
done
SNAPPIER_SERVER_VERSION=2.0.8-5 bash "$W/s.sh" --built-in || fail "--built-in says no for 2.0.8-5"
SNAPPIER_SERVER_VERSION=2.0.7-15 bash "$W/s.sh" --built-in && fail "--built-in says yes for 2.0.7-15"
echo "comskip-resume test passed: interrupted scan retried once, finished and unscanned left alone, deleted dropped, off from 2.0.8-5"
