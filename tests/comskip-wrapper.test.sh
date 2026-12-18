#!/bin/bash
# [mackid1993/snappier-server] Regression test for the Comskip wrapper. Runs the
# real wrapper against a stand-in Comskip and fails the image build if it stops
# passing the thread count (default, COMSKIP_THREADS, 0, a --threads the server
# sets itself), or loses the exit code.
#
# Usage: comskip-wrapper.test.sh [path to wrapper]   (default /usr/local/bin/comskip)

set -u
WRAPPER="${1:-/usr/local/bin/comskip}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "comskip-wrapper test FAILED: $*" >&2; exit 1; }

cat > "$WORK/fake-comskip" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/calls"
last="${*: -1}"; rc="${last##*-rc}"; rc="${rc%%.*}"
exit "$rc"
EOF
chmod +x "$WORK/fake-comskip"
export COMSKIP_REAL="$WORK/fake-comskip" FAKE_DIR="$WORK" METADATA_FIXER_DIR=/nonexistent
run() { : > "$WORK/calls"; "$WRAPPER" "$@" > /dev/null 2>&1; }

unset COMSKIP_THREADS
run --ini=x a-rc0.mkv; rc=$?
[[ $rc -eq 0 ]] || fail "exit $rc, expected 0"
grep -q -- '--threads=4 ' "$WORK/calls" || fail "default of 4 threads not passed: $(cat "$WORK/calls")"

COMSKIP_THREADS=8 run --ini=x b-rc1.mkv; rc=$?
[[ $rc -eq 1 ]] || fail "exit $rc, expected 1 (no commercials)"
grep -q -- '--threads=8 ' "$WORK/calls" || fail "COMSKIP_THREADS=8 not passed"

COMSKIP_THREADS=0 run --ini=x c-rc0.mkv
grep -q -- '--threads=' "$WORK/calls" && fail "COMSKIP_THREADS=0 still passed a thread count"

COMSKIP_THREADS= run --ini=x d-rc0.mkv
grep -q -- '--threads=4 ' "$WORK/calls" || fail "an empty COMSKIP_THREADS did not fall back to 4"

COMSKIP_THREADS=6 run --threads=2 --ini=x e-rc0.mkv
[[ $(grep -o -- '--threads=' "$WORK/calls" | wc -l) -eq 1 ]] && grep -q -- '--threads=2 ' "$WORK/calls" \
  || fail "a --threads from the caller was not kept as the only one: $(cat "$WORK/calls")"

echo "comskip-wrapper test passed: default 4, override, 0, empty, caller's --threads, exit codes kept"
