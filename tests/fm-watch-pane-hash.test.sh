#!/usr/bin/env bash
# Behavior tests for the pane staleness hash (bin/fm-watch.sh hash_pane).
#
# A live capture of an idle Claude Code pane (docs/verification/runtime-backends.md
# "Idle pane text drift") found three fragments that change with no worker
# activity: the idle-return hint, the `─` rule rows (they follow the pane width),
# and the header's working-directory text. A stopped pane whose hash moves is
# re-woken, so hash_pane rewrites only those fragments. Each case pairs what must
# hash the same with what must still differ: a normalizer that only proved the
# quiet direction would be indistinguishable from hashing nothing.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-pane-hash)
export LC_ALL=en_US.UTF-8

# The watcher's own function, sourced the way the other watcher cases do.
pane_hash() {  # <text> -> the md5 hash_pane prints for that exact capture
  FM_STATE_OVERRIDE="$TMP_ROOT/state" TEXT=$1 \
    bash -c '. "$1" && printf "%s" "$TEXT" | hash_pane' _ "$WATCH"
}

mkdir -p "$TMP_ROOT/state"

rule() {  # <width> -> a rule row of that many box-drawing characters
  local n=$1 out=''
  while [ "$n" -gt 0 ]; do out="${out}─"; n=$((n - 1)); done
  printf '%s' "$out"
}

# A capture shaped like the real one: header, transcript, titled composer rule,
# prompt row, bottom rule, footer. <width> sets the rule rows, <cwd> the header.
capture() {  # <width> <cwd> [<footer-suffix>]
  local width=$1 cwd=$2 suffix=${3:-}
  printf ' ▝▝   ▝▝   %s\n\n⏺ alpha\n\n%s fm-worker ──\n❯ \n%s\n  ⏵⏵ auto mode on (shift+tab to cycle)%s' \
    "$cwd" "$(rule $((width - 14)))" "$(rule "$width")" "$suffix"
}

HINT='                new task? /clear to save 54.6k tokens'

test_plain_text_hashes_exactly_as_before() {
  local text
  for text in 'idle prompt, finished' 'done: PR opened https://example.test/pr/1' '❯ ' '⏺ alpha' \
    '✻ Worked for 2s · done 10:41 AM' 'a-b─c── d' $'two\nrows'; do
    [ "$(pane_hash "$text")" = "$(hash_text "$text")" ] \
      || fail "plain text changed its hash: [$text]"
  done
  pass "text without the drifting fragments hashes exactly as it always did"
}

test_the_idle_return_hint_does_not_move_the_hash() {
  local bare hinted other own_row mid
  bare=$(capture 100 /work/project)
  hinted=$(capture 100 /work/project "$HINT")
  other=$(capture 100 /work/project '    new task? /clear to save 987 tokens')
  [ "$bare" != "$hinted" ] || fail "the fixture hint is not part of the capture, so the case proves nothing"
  [ "$(pane_hash "$bare")" = "$(pane_hash "$hinted")" ] || fail "the appended idle hint moved the hash"
  [ "$(pane_hash "$hinted")" = "$(pane_hash "$other")" ] || fail "a different token count moved the hash"
  own_row="$bare"$'\n''  new task? /clear to save 54.6k tokens'
  [ "$(pane_hash "$bare")" = "$(pane_hash "$own_row")" ] || fail "the hint alone on a row moved the hash"
  mid=${bare/'⏺ alpha'/$'⏺ alpha\n  new task? /clear to save 1.2k tokens'}
  [ "$(pane_hash "$bare")" = "$(pane_hash "$mid")" ] || fail "the hint on a row inside the pane moved the hash"
  pass "the idle-return hint, in either position and with any token count, does not move the hash"
}

test_a_pane_width_change_does_not_move_the_hash() {
  local narrow wide
  narrow=$(capture 93 /work/project)
  wide=$(capture 119 /work/project)
  [ "$narrow" != "$wide" ] || fail "the fixture widths do not differ"
  [ "$(pane_hash "$narrow")" = "$(pane_hash "$wide")" ] || fail "a rule row of a different width moved the hash"
  pass "rule rows that follow the pane width do not move the hash"
}

test_the_header_working_directory_does_not_move_the_hash() {
  [ "$(pane_hash "$(capture 100 /work/project)")" = "$(pane_hash "$(capture 100 '/work/pro…')")" ] \
    || fail "an ellipsized header working directory moved the hash"
  pass "the header's working-directory text does not move the hash"
}

test_real_output_still_moves_the_hash() {
  local idle hinted
  idle=$(capture 100 /work/project)
  hinted=$(capture 100 /work/project "$HINT")
  [ "$(pane_hash "$idle")" != "$(pane_hash "$idle"$'\n''⏺ charlie')" ] || fail "a new line of worker output did not move the hash"
  [ "$(pane_hash "$hinted")" != "$(pane_hash "$hinted"$'\n''⏺ charlie')" ] \
    || fail "a new line of worker output did not move the hash while the idle hint was shown"
  [ "$(pane_hash "$idle")" != "$(pane_hash "${idle/alpha/bravo}")" ] || fail "changed transcript text did not move the hash"
  [ "$(pane_hash "$idle")" != "$(pane_hash "${idle/auto mode on/manual mode on}")" ] || fail "a changed footer did not move the hash"
  pass "every other change, including a new line of worker output, still moves the hash"
}

test_plain_text_hashes_exactly_as_before
test_the_idle_return_hint_does_not_move_the_hash
test_a_pane_width_change_does_not_move_the_hash
test_the_header_working_directory_does_not_move_the_hash
test_real_output_still_moves_the_hash
