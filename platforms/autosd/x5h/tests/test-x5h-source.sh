#!/usr/bin/env bash
# x5h-source with a fake systemctl: show, set, rollback and reset.
set -u
name=test-x5h-source
here=$(cd "$(dirname "$0")" && pwd); s="$here/../scripts/x5h-source"
fail() { echo "TEST_FAIL $name reason=$1"; exit 1; }
exact() { [ "$1" = "$2" ] || fail "$3 out=$1"; }
[ -x "$s" ] || fail script_missing
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/systemctl" <<'EOF2'
#!/bin/sh
echo "$*" >> "$LOG"
[ "$*" != "${FAILING:-none}" ] || exit 1
if [ "$1" = is-active ]; then
  if [ "$2" = "${INACTIVE:-none}" ]; then echo inactive; exit 3; fi
  echo active
fi
exit 0
EOF2
chmod +x "$tmp/systemctl"
F="$tmp/source.env"; T="$tmp/reset"
run() { LOG="$tmp/log" SYSTEMCTL="$tmp/systemctl" X5H_SOURCE_FILE="$F" X5H_SOURCE_TRIGGER="$T" bash "$s" "$@"; }
reset_log() { : > "$tmp/log"; }
# The restart, then the three reset commands, in this order.
seq_ok() { grep -v '^is-active' "$tmp/log" | tr '\n' '|'; }

rm -f "$F"; out=$(run) || fail show_default_rc
exact "$out" 'X5H_SOURCE source=carla' show_default
echo 'X5H_SOURCE=video' > "$F"; out=$(run)
exact "$out" 'X5H_SOURCE source=carla' show_unknown
echo 'X5H_SOURCE=clips' > "$F"; out=$(run)
exact "$out" 'X5H_SOURCE source=clips' show_clips

echo 'X5H_SOURCE=carla' > "$F"; reset_log
out=$(run set clips) || fail "set_clips_rc $out"
exact "$out" 'X5H_SOURCE source=clips' set_clips
exact "$(cat "$F")" 'X5H_SOURCE=clips' set_clips_file
exact "$(seq_ok)" 'restart x5h-clips.service|stop score-lm.service|kill -s USR2 x5h-si-link.service|start score-lm.service|' set_clips_log
ls "$tmp" | grep -q 'tmp' && fail tmp_left

echo 'X5H_SOURCE=carla' > "$F"; reset_log; rc=0
out=$(run set bogus) || rc=$?
exact "$out" 'X5H_SOURCE_FAIL reason=usage' set_bogus
[ "$rc" -eq 1 ] || fail set_bogus_rc
exact "$(cat "$F")" 'X5H_SOURCE=carla' set_bogus_file
[ ! -s "$tmp/log" ] || fail set_bogus_log

for mode in FAILING INACTIVE; do
  echo 'X5H_SOURCE=carla' > "$F"; reset_log; rc=0
  if [ $mode = FAILING ]; then out=$(FAILING='restart x5h-clips.service' run set clips) || rc=$?
  else out=$(INACTIVE=x5h-clips.service run set clips) || rc=$?; fi
  exact "$out" 'X5H_SOURCE_FAIL reason=clips_unit' "unit_$mode"
  [ "$rc" -eq 1 ] || fail "unit_${mode}_rc"
  exact "$(cat "$F")" 'X5H_SOURCE=carla' "unit_${mode}_file"
  grep -q 'stop score-lm.service' "$tmp/log" && fail "unit_${mode}_reset_ran"
done

echo 'X5H_SOURCE=clips' > "$F"; reset_log
out=$(FAILING='restart x5h-clips.service' run set carla) || fail "set_carla_rc $out"
exact "$out" 'X5H_SOURCE source=carla' set_carla
grep -q '^start score-lm.service' "$tmp/log" || fail set_carla_no_reset

echo 'X5H_SOURCE=carla' > "$F"; reset_log; rc=0
out=$(FAILING='start score-lm.service' run set clips) || rc=$?
exact "$out" 'X5H_SOURCE_FAIL reason=reset' set_reset_fails
[ "$rc" -eq 1 ] || fail set_reset_fails_rc

reset_log; : > "$T"
out=$(run reset) || fail "reset_rc $out"
exact "$out" 'X5H_SOURCE_RESET' reset_marker
[ ! -e "$T" ] || fail trigger_left
exact "$(seq_ok)" 'stop score-lm.service|kill -s USR2 x5h-si-link.service|start score-lm.service|' reset_log

echo "TEST_PASS $name"
