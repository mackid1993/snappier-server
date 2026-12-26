#!/bin/bash
# [mackid1993/snappier-server] Regression test for the Comskip wrapper. Runs the real wrapper against a stand-in
# Comskip and fails the image build unless servers older than 2.0.8 get two scans at a time at low priority, newer
# and unknown ones get plain Comskip, and arguments, exit codes, crashes and stops are handled in both cases.
#
# Usage: comskip-wrapper.test.sh [path to wrapper]   (default /usr/local/bin/comskip)

set -u
W="${1:-/usr/local/bin/comskip}"
D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
fail() { echo "comskip-wrapper test FAILED: $*" >&2; exit 1; }

# The stand-in notes its arguments and priority, and how many of it run at once.
cat > "$D/real" <<'EOF'
#!/bin/bash
echo "$*|$(nice)|$(ionice -p $$)" >> "$D/calls"
( flock 7; n=$(( $(cat "$D/now" 2>/dev/null || echo 0) + 1 )); echo $n > "$D/now"; echo $n >> "$D/peak" ) 7> "$D/l"
f="${*: -1}"
case "$f" in *crash*) kill -9 $$ ;; *hang*) exec sleep 61.7 ;; *) sleep 1.5 ;; esac
( flock 7; echo $(( $(cat "$D/now") - 1 )) > "$D/now" ) 7> "$D/l"
r="${f##*-rc}"; exit "${r%%.*}"
EOF
chmod +x "$D/real"
export D COMSKIP_REAL="$D/real" COMSKIP_SLOTS="$D/slots" SNAPPIER_SERVER_VERSION
reset() { : > "$D/calls"; : > "$D/peak"; echo 0 > "$D/now"; }
peak() { sort -n "$D/peak" | tail -1; }
base="$(nice)"

# 2.0.8 and newer, and unknown versions: Comskip directly, no limit, no change of priority.
for v in 2.0.8 2.0.8-1 2.0.8-6 2.0.9 2.0.10-1 2.1.0-1 3.0.0 "" beta 2.0.7-x; do
  SNAPPIER_SERVER_VERSION="$v"; reset
  "$W" --ini=x "a b-rc1.mkv"; [[ $? -eq 1 ]] || fail "version '$v': exit code lost"
  grep -q "^--ini=x a b-rc1.mkv|$base|" "$D/calls" || fail "version '$v': not started directly: $(cat "$D/calls")"
  [[ ! -e "$D/slots" ]] || fail "version '$v': took a place in the line"
done
SNAPPIER_SERVER_VERSION=2.0.8-6; reset
for i in 1 2 3 4; do "$W" "p$i-rc0.mkv" & done; wait
[[ "$(peak)" -gt 2 ]] || fail "2.0.8-6: scans were held back"

# Older versions.
for v in 2.0.7 2.0.7-15 1.9.9-3; do
  SNAPPIER_SERVER_VERSION="$v"; reset
  "$W" --ini=x "a b-rc0.mkv"; [[ $? -eq 0 ]] || fail "$v: exit code 0 lost"
  "$W" --ini=x b-rc1.mkv; [[ $? -eq 1 ]] || fail "$v: exit code 1 lost"
  grep -q "^--ini=x a b-rc0.mkv|$((base + 10))|idle" "$D/calls" || fail "$v: arguments or priority: $(cat "$D/calls")"
done
reset
for i in 1 2 3 4 5 6 7; do "$W" "p$i-rc0.mkv" & sleep .15; done; wait
[[ "$(peak)" -eq 2 ]] || fail "$(peak) scans at once, expected 2"
[[ "$(wc -l < "$D/calls")" -eq 7 ]] || fail "a scan was lost: $(cat "$D/calls")"

# A crash gives its place back.
"$W" crash-rc0.mkv 2>/dev/null; "$W" crash-rc0.mkv 2>/dev/null
s=$SECONDS; "$W" c-rc0.mkv; [[ $((SECONDS - s)) -lt 6 ]] || fail "a crash kept its place"
# A stop reaches Comskip.
"$W" hang.mkv & p=$!; sleep .7; kill -TERM $p; wait $p; [[ $? -eq 143 ]] || fail "a stop was not passed on"
pgrep -f "sleep 61.7" > /dev/null && fail "Comskip kept running after a stop"
# A stopped caller does not hold up the line.
"$W" h1-hang.mkv & a=$!; "$W" h2-hang.mkv & b=$!; sleep .7; "$W" q-rc0.mkv & c=$!; sleep .5
kill $c; wait $c; kill $a $b; wait
s=$SECONDS; "$W" z-rc0.mkv; [[ $((SECONDS - s)) -lt 7 ]] || fail "a stopped caller holds up the line"

echo "comskip-wrapper test passed: plain Comskip on 2.0.8 and newer; two at a time, low priority on older versions"
