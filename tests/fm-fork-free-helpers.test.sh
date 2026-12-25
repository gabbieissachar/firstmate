#!/usr/bin/env bash
# tests/fm-fork-free-helpers.test.sh - the pure-bash stand-ins that the
# watcher, drain, and lock paths use instead of forking small external
# commands every cycle. Each case compares the helper with the command it
# replaces on the same input, under every available Bash (stock macOS
# /bin/bash 3.2 included) and under both the C and a UTF-8 locale, so an edge
# case where the two disagree fails here instead of drifting silently.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fork-free-helpers)

# Every distinct Bash this host offers: the running one, stock /bin/bash, and
# whatever `bash` resolves to on PATH.
test_interpreters() {
  local seen='' candidate version
  for candidate in "${BASH:-bash}" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    # shellcheck disable=SC2016 # Expanded by the candidate interpreter.
    version=$("$candidate" -c 'printf "%s" "$BASH_VERSION"' 2>/dev/null) || continue
    case " $seen " in *" $version "*) continue ;; esac
    seen="$seen $version"
    printf '%s\n' "$candidate"
  done
}

test_locales() {
  printf '%s\n' C
  if locale -a 2>/dev/null | grep -qx 'C.UTF-8'; then
    printf '%s\n' C.UTF-8
  elif locale -a 2>/dev/null | grep -qx 'en_US.UTF-8'; then
    printf '%s\n' en_US.UTF-8
  fi
}

# Run <script> under every interpreter and locale; any output is a mismatch
# report and fails the case.
run_everywhere() {  # <label> <script> [args...]
  local label=$1 script=$2 interpreter loc out
  shift 2
  while IFS= read -r interpreter; do
    while IFS= read -r loc; do
      out=$(LC_ALL=$loc FM_STATE_OVERRIDE="$TMP_ROOT/state" "$interpreter" "$script" "$ROOT" "$@" 2>&1) \
        || fail "$label failed under $interpreter ($loc): $out"
      [ -z "$out" ] || fail "$label differs under $interpreter ($loc):"$'\n'"$out"
    done < <(test_locales)
  done < <(test_interpreters)
}

test_path_helpers_match_dirname_and_basename() {
  local script="$TMP_ROOT/paths.sh" cases="$TMP_ROOT/path-cases"
  # NUL-separated so paths may carry newlines.
  printf '%s\0' '' / // /// a a/ a// /a /a/ //a a/b a/b/ a//b //a//b/ . .. ./ ../x \
    'a b/c d' 'a/-x' $'a\n/b' $'a/b\n' $'x\n' $'a/b\n\n' $'a\n' $'\n' $'/\n' $'a/\n/' \
    'state/crew.status' '/abs/state/.seen-x' 'x.y.z/.status' '*/?' 'a/[b]' \
    $'caf\xc3\xa9/\xc3\xbc.status' $'\xff\xfe/\xc3.x' $'a/\xff/' > "$cases"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
while IFS= read -r -d '' p; do
  fm_dirname_to got "$p"
  want=$(dirname -- "$p")
  [ "$got" = "$want" ] || printf 'dirname %q: helper %q, command %q\n' "$p" "$got" "$want"
  fm_basename_to got "$p"
  want=$(basename -- "$p")
  [ "$got" = "$want" ] || printf 'basename %q: helper %q, command %q\n' "$p" "$got" "$want"
done < "$2"
SH
  run_everywhere "path helpers" "$script" "$cases"
  pass "fm_dirname_to and fm_basename_to match dirname and basename on every edge case"
}

test_epoch_helper_matches_date_and_never_forks_more() {
  local script="$TMP_ROOT/epoch.sh" shim="$TMP_ROOT/epoch-shim" log="$TMP_ROOT/epoch-date.log"
  mkdir -p "$shim"
  cat > "$shim/date" <<SH
#!/bin/sh
printf 'date\n' >> "$log"
exec $(command -v date) "\$@"
SH
  chmod +x "$shim/date"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    'PATH="$2:$PATH"' \
    ': > "$3"' \
    'before=$(/bin/date +%s)' \
    'fm_epoch_seconds_to now' \
    'after=$(/bin/date +%s)' \
    'case "$now" in ""|*[!0-9]*) printf "not epoch seconds: %q\n" "$now" ;; esac' \
    '[ "$now" -ge "$before" ] && [ "$now" -le "$after" ] || printf "%s outside [%s, %s]\n" "$now" "$before" "$after"' \
    'forks=$(grep -c . "$3" || true)' \
    'if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then' \
    '  [ "$forks" -eq 0 ] || printf "bash %s ran date %s times\n" "$BASH_VERSION" "$forks"' \
    'else' \
    '  [ "$forks" -eq 1 ] || printf "bash %s ran date %s times, not exactly once\n" "$BASH_VERSION" "$forks"' \
    'fi' > "$script"
  run_everywhere "epoch helper" "$script" "$shim" "$log"
  pass "fm_epoch_seconds_to reads the clock like date +%s and forks date at most as often"
}

# Bash before 5.3 serves printf's %(%s)T -1 from time(3), which lags the realtime
# clock (and so a file stamped a moment earlier) for up to a tick after each
# second boundary; the watcher then aged a just-written marker as 999999.
# Read just after three boundaries, where that lag shows; Bash without
# EPOCHREALTIME forks date, which reads the realtime clock itself.
test_epoch_helper_never_reads_behind_the_realtime_clock() {
  local script="$TMP_ROOT/epoch-boundary.sh"
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    '[ -n "${EPOCHREALTIME:-}" ] || exit 0' \
    'for _ in 1 2 3; do' \
    '  start=${EPOCHREALTIME%%[!0-9]*}' \
    '  while :; do fine=$EPOCHREALTIME; [ "${fine%%[!0-9]*}" = "$start" ] || break; done' \
    '  fm_epoch_seconds_to now' \
    '  [ "$now" -ge "${fine%%[!0-9]*}" ] || printf "read %s just after the realtime clock reached %s\n" "$now" "$fine"' \
    'done' > "$script"
  run_everywhere "epoch boundary" "$script"
  pass "fm_epoch_seconds_to never reads a second earlier than the realtime clock"
}

# EPOCHREALTIME's decimal separator follows the locale: ".", ",", or the
# multibyte Arabic U+066B. A helper that strips only "." and "," left the
# separator and fraction in place, so every arithmetic use of it failed and
# supervision read as down. Check both a simulated separator (Bash ignores
# assignments to EPOCHREALTIME until it is unset) and a real locale that
# renders one, wherever the host has it installed.
test_epoch_helper_handles_locale_decimal_separators() {
  local script="$TMP_ROOT/epoch-locale.sh" loc out interpreter
  # shellcheck disable=SC2016 # Expanded by the child shell.
  printf '%s\n' '. "$1/bin/fm-wake-lib.sh"' \
    '[ "${BASH_VERSINFO[0]}" -ge 5 ] || exit 0' \
    'if [ "$2" = simulated ]; then' \
    '  unset EPOCHREALTIME' \
    '  for sep in . , "$(printf "\\331\\253")"; do' \
    '    EPOCHREALTIME="1796210564${sep}099754"' \
    '    fm_epoch_seconds_to now' \
    '    [ "$now" = 1796210564 ] || printf "separator %q gave %q\n" "$sep" "$now"' \
    '  done' \
    'else' \
    '  before=$(/bin/date +%s)' \
    '  fm_epoch_seconds_to now' \
    '  after=$(/bin/date +%s)' \
    '  case "$now" in ""|*[!0-9]*) printf "real clock %q gave non-integer %q\n" "$EPOCHREALTIME" "$now"; exit 0 ;; esac' \
    '  { [ "$now" -ge "$before" ] && [ "$now" -le "$after" ]; } || printf "real clock %q gave %q outside %s..%s\n" "$EPOCHREALTIME" "$now" "$before" "$after"' \
    'fi' > "$script"
  while IFS= read -r interpreter; do
    out=$(LC_ALL=C "$interpreter" "$script" "$ROOT" simulated 2>&1) \
      || fail "simulated locale separators failed under $interpreter: $out"
    [ -z "$out" ] || fail "simulated locale separators differ under $interpreter:"$'\n'"$out"
    for loc in ar_EG.UTF-8 ar_SA.UTF-8 de_DE.UTF-8 fr_FR.UTF-8; do
      # locale -a spells the codeset ".UTF-8" or ".utf8" depending on the host.
      locale -a 2>/dev/null | grep -qxiE "${loc%.UTF-8}\.utf-?8" || continue
      out=$(LC_ALL=$loc "$interpreter" "$script" "$ROOT" real 2>&1) \
        || fail "real $loc clock failed under $interpreter: $out"
      [ -z "$out" ] || fail "real $loc clock differs under $interpreter:"$'\n'"$out"
    done
  done < <(test_interpreters)
  pass "fm_epoch_seconds_to yields integer seconds for dot, comma, and Arabic decimal separators"
}

test_signal_seen_path_and_lock_abs_path_are_unchanged() {
  local script="$TMP_ROOT/seen.sh" dir="$TMP_ROOT/lockdir"
  mkdir -p "$dir/sub" "$TMP_ROOT/state"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
state=$2
for f in "$state/crew.status" "$state/a.b.c.status" "state/x.status" ".status" \
  "$state/crew.turn-ended" "$state/dir/" "x" "a.b/" "/" "$state/q.status.bak"; do
  got=$(fm_wake_signal_seen_path "$state" "$f")
  case "$f" in
    *.status)
      task=$(basename "$f"); task=${task%.status}
      want=$(printf '%s/.seen-%s' "$state" "$(printf '%s.status' "$task" | tr '.' '_')")
      ;;
    *) want=$(printf '%s/.seen-%s' "$state" "$(basename "$f" | tr '.' '_')") ;;
  esac
  [ "$got" = "$want" ] || printf 'seen path %q: helper %q, commands %q\n' "$f" "$got" "$want"
done
cd "$3" || exit 1
for p in "$3/x.lock" "$3/sub/x.lock" "$3//sub//x.lock" "sub/x.lock" "x.lock" "sub/x.lock/" "./sub/../x.lock"; do
  got=$(fm_lock_abs_path "$p")
  want="$(cd "$(dirname "$p")" && pwd -P)/$(basename "$p")"
  [ "$got" = "$want" ] || printf 'lock path %q: helper %q, commands %q\n' "$p" "$got" "$want"
done
SH
  run_everywhere "seen and lock paths" "$script" "$TMP_ROOT/state" "$dir"
  pass "signal seen paths and absolute lock paths are byte-identical to the dirname/basename/tr forms"
}

test_recovery_marker_read_accepts_exactly_one_newline() {
  local script="$TMP_ROOT/marker.sh" cases="$TMP_ROOT/marker-cases"
  mkdir -p "$cases"
  printf 'pending:handling:g1\n' > "$cases/one"
  printf 'pending:handling:g1' > "$cases/unterminated"
  printf 'pending:handling:g1\npending:handling:g2\n' > "$cases/two"
  printf 'pending:handling:g1\ntrailing-partial' > "$cases/partial-second"
  : > "$cases/empty"
  printf '\n' > "$cases/blank"
  printf 'announced:downtime:g\0x\n' > "$cases/nul"
  printf 'acked:handling:g1\r\n' > "$cases/crlf"
  printf 'pending:handling:g1\n\n' > "$cases/blank-second"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
for marker in "$2"/*; do
  # The replaced reference: one newline byte by wc -l, then the same token read.
  want=reject
  if [ "$(wc -l < "$marker" | tr -d '[:space:]')" = 1 ] && IFS= read -r line < "$marker"; then
    case "$line" in
      pending:handling:*|pending:downtime:*|announced:handling:*|announced:downtime:*|acked:handling:*|acked:downtime:*)
        case "${line##*:}" in ''|*[!A-Za-z0-9._-]*) ;; *) want="accept:$line" ;; esac ;;
    esac
  fi
  if fm_recovery_marker_read "$marker"; then got="accept:$FM_RECOVERY_MARKER_TOKEN"; else got=reject; fi
  [ "$got" = "$want" ] || printf 'marker %s: helper %q, reference %q\n' "${marker##*/}" "$got" "$want"
done
SH
  run_everywhere "recovery marker read" "$script" "$cases"
  pass "recovery marker reads accept exactly the one-line records wc -l accepted"
}

test_window_to_task_matches_the_meta_pipeline() {
  local script="$TMP_ROOT/window.sh" state="$TMP_ROOT/window-state"
  mkdir -p "$state"
  printf 'window=sess:w1\nbackend=tmux\n' > "$state/alpha.meta"
  printf 'window=old\nwindow=sess:w2\n' > "$state/beta.meta"
  printf 'terminal=term-3\nwindow=\n' > "$state/gamma.meta"
  printf 'window=a=b=c' > "$state/delta.meta"
  printf 'window=sess:w5\r\n' > "$state/eps.meta"
  printf ' window=sess:w6\nwindow= sess:w6 \n' > "$state/zeta.meta"
  printf 'terminal=t7\nterminal=\n' > "$state/eta.meta"
  mkdir -p "$state/dir.meta"
  printf 'window=sess:w9\n' > "$state/theta.meta"
  chmod 000 "$state/theta.meta"
  cat > "$script" <<'SH'
. "$1/bin/fm-classify-lib.sh"
state=$2
reference() {  # the replaced grep | tail -1 | cut -d= -f2- lookup
  local w=$1 meta mw mt t
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    mw=$(grep '^window=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    mt=$(grep '^terminal=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    [ "$mw" = "$w" ] || [ "$mt" = "$w" ] || continue
    t=$(basename "$meta"); printf '%s' "${t%.meta}"; return 0
  done
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}
for w in sess:w1 old sess:w2 term-3 '' a=b=c a sess:w5 $'sess:w5\r' ' sess:w6 ' sess:w6 t7 sess:w9 sess:fm-fallback-x unknown; do
  got=$(window_to_task "$w" "$state")
  want=$(reference "$w")
  [ "$got" = "$want" ] || printf 'window %q: helper %q, pipeline %q\n' "$w" "$got" "$want"
done
SH
  run_everywhere "window_to_task" "$script" "$state"
  chmod 600 "$state/theta.meta"
  pass "window_to_task resolves every recorded window exactly as the grep/tail/cut pipeline did"
}

test_classify_stat_helpers_read_the_kernel_name_once() {
  local script="$TMP_ROOT/uname.sh" shim="$TMP_ROOT/uname-shim" log="$TMP_ROOT/uname.log" file="$TMP_ROOT/sized"
  mkdir -p "$shim"
  cat > "$shim/uname" <<SH
#!/bin/sh
printf 'uname\n' >> "$log"
exec $(command -v uname) "\$@"
SH
  chmod +x "$shim/uname"
  printf 'caf\303\251 bytes\n' > "$file"
  cat > "$script" <<'SH'
PATH="$2:$PATH"
: > "$3"
. "$1/bin/fm-classify-lib.sh"
for _ in 1 2 3 4 5; do
  size=$(_fm_status_file_size "$4")
  [ "$size" = "$(LC_ALL=C wc -c < "$4" | tr -d ' ')" ] || printf 'size %q\n' "$size"
  mtime=$(_fm_status_file_mtime "$4")
  case "$mtime" in ''|*[!0-9]*) printf 'mtime %q\n' "$mtime" ;; esac
  _fm_open_decisions_file_ident "$4" >/dev/null || printf 'identity unreadable\n'
done
calls=$(grep -c . "$3" || true)
[ "$calls" -eq 1 ] || printf 'uname ran %s times for 15 stat reads\n' "$calls"
SH
  run_everywhere "classify stat helpers" "$script" "$shim" "$log" "$file"
  pass "classify stat helpers resolve the kernel name once per process"
}

test_status_identity_and_size_read_with_one_stat() {
  local script="$TMP_ROOT/ident-size.sh" shim="$TMP_ROOT/stat-shim" log="$TMP_ROOT/stat.log" file="$TMP_ROOT/ident-sized"
  local weak_shim="$TMP_ROOT/stat-weak-shim"
  mkdir -p "$shim" "$weak_shim"
  cat > "$shim/stat" <<SH
#!/bin/sh
printf 'stat\n' >> "$log"
exec $(command -v stat) "\$@"
SH
  chmod +x "$shim/stat"

  # Reports birth epoch 0 in the third tab field, as a filesystem without birth times does.
  cat > "$weak_shim/stat" <<SH
#!/bin/sh
$(command -v stat) "\$@" | awk -F '\t' -v OFS='\t' 'NF >= 3 { \$3 = 0 } 1'
SH
  chmod +x "$weak_shim/stat"
  printf 'caf\303\251 bytes\n' > "$file"
  cat > "$script" <<'SH'
PATH="$2:$PATH"
. "$1/bin/fm-classify-lib.sh"
ident=$(_fm_open_decisions_file_ident "$4") || printf 'identity unreadable\n'
size=$(_fm_status_file_size "$4")
case "$ident" in strong:*:*:*|weak:*:*) ;; *) printf 'identity %q\n' "$ident" ;; esac
: > "$3"
_fm_status_read_ident_size "$4" || printf 'paired read failed\n'
[ "$_FM_STAT_IDENTITY" = "$ident" ] || printf 'paired identity %q, single %q\n' "$_FM_STAT_IDENTITY" "$ident"
[ "$_FM_STAT_SIZE" = "$size" ] || printf 'paired size %q, single %q\n' "$_FM_STAT_SIZE" "$size"
if [ "$(uname -s)" != Darwin ]; then
  calls=$(grep -c . "$3" || true)
  [ "$calls" -eq 1 ] || printf 'paired read ran stat %s times\n' "$calls"
fi
_fm_status_read_ident_size "$4.missing" && printf 'missing file read succeeded\n'
FM_STATUS_IDENTITY_READER=echo FM_STATUS_SIZE_READER=echo _fm_status_read_ident_size "$4" \
  || printf 'injected read failed\n'
[ "$_FM_STAT_IDENTITY:$_FM_STAT_SIZE" = "$4:$4" ] || printf 'injected readers ignored\n'
if [ "$(uname -s)" != Darwin ]; then
  want="weak:$(stat -c '%d:%i' "$4")"
  PATH="$5:$PATH"
  ident=$(_fm_open_decisions_file_ident "$4") || printf 'weak identity unreadable\n'
  [ "$ident" = "$want" ] || printf 'weak identity %q, want %q\n' "$ident" "$want"
  _fm_status_read_ident_size "$4" || printf 'weak paired read failed\n'
  [ "$_FM_STAT_IDENTITY" = "$want" ] || printf 'weak paired identity %q, want %q\n' "$_FM_STAT_IDENTITY" "$want"
  [ "$_FM_STAT_SIZE" = "$size" ] || printf 'weak paired size %q, want %q\n' "$_FM_STAT_SIZE" "$size"
fi
SH
  run_everywhere "status identity and size read" "$script" "$shim" "$log" "$file" "$weak_shim"
  pass "status identity and size come from one stat read and match the single helpers"
}

test_file_read_helper_matches_cat_capture() {
  local script="$TMP_ROOT/readfile.sh" alone="$TMP_ROOT/readfile-alone.sh" cases="$TMP_ROOT/readfile-cases"
  mkdir -p "$cases/dir"
  printf 'one\n' > "$cases/one"
  printf 'no newline' > "$cases/nonl"
  printf 'a\n\n\n' > "$cases/trailing"
  printf '\n\nlead' > "$cases/leading"
  : > "$cases/empty"
  printf 'crlf\r\n' > "$cases/crlf"
  printf 'ab\0cd\n' > "$cases/nul"
  printf 'tab\there  \n' > "$cases/tabs"
  printf -- '-dash\n' > "$cases/-dash"
  printf 'locked\n' > "$cases/unreadable"
  chmod 000 "$cases/unreadable"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
. "$1/bin/fm-classify-lib.sh"
{
for f in "$2"/one "$2"/nonl "$2"/trailing "$2"/leading "$2"/empty "$2"/crlf "$2"/nul "$2"/tabs "$2"/-dash \
  "$2"/unreadable "$2"/dir "$2"/missing; do
  want=$(LC_ALL=C command cat "$f" 2>/dev/null); wrc=$?
  got=stale; fm_read_file_to got "$f"; grc=$?
  [ "$wrc" = "$grc" ] && [ "$want" = "$got" ] \
    || printf 'fm_read_file_to %s: rc %s/%s text %q/%q\n' "${f##*/}" "$wrc" "$grc" "$want" "$got"
  got=stale; _fm_read_file_to got "$f"; grc=$?
  [ "$wrc" = "$grc" ] && [ "$want" = "$got" ] \
    || printf '_fm_read_file_to %s: rc %s/%s text %q/%q\n' "${f##*/}" "$wrc" "$grc" "$want" "$got"
done
} 2>/dev/null
SH
  # The classifier alone (no wake library loaded) keeps the original cat.
  cat > "$alone" <<'SH'
. "$1/bin/fm-classify-lib.sh"
command -v fm_read_file_to >/dev/null 2>&1 && printf 'wake library leaked into the classifier-only shell\n'
{
for f in "$2"/one "$2"/trailing "$2"/nul "$2"/unreadable "$2"/missing; do
  want=$(LC_ALL=C command cat "$f" 2>/dev/null); wrc=$?
  got=stale; _fm_read_file_to got "$f"; grc=$?
  [ "$wrc" = "$grc" ] && [ "$want" = "$got" ] \
    || printf 'classifier-only _fm_read_file_to %s: rc %s/%s text %q/%q\n' "${f##*/}" "$wrc" "$grc" "$want" "$got"
done
} 2>/dev/null
SH
  run_everywhere "file read helper" "$script" "$cases"
  run_everywhere "file read helper (classifier alone)" "$alone" "$cases"
  chmod 600 "$cases/unreadable"
  pass "fm_read_file_to captures a file exactly as cat did, in the wake library and the classifier alone"
}

test_file_read_of_a_large_file_is_prompt() {
  local script="$TMP_ROOT/readlarge.sh" file="$TMP_ROOT/large.status"
  awk 'BEGIN { for (i = 0; i < 5000; i++) printf "working [key=k%06d]: %058d\n", i, i }' > "$file"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
want=$(cat "$2")
SECONDS=0
fm_read_file_to got "$2" || printf 'large file read failed\n'
[ "$SECONDS" -lt 10 ] || printf 'reading %s characters took %s seconds\n' "${#want}" "$SECONDS"
[ "$got" = "$want" ] || printf 'large file read %s characters, cat read %s\n' "${#got}" "${#want}"
SH
  run_everywhere "large file read" "$script" "$file"
  pass "fm_read_file_to reads a large status log promptly and completely"
}

test_file_read_of_a_vanished_file_survives_errexit() {
  local script="$TMP_ROOT/vanished.sh"
  # A lock file can vanish between two commands. Bash 5.2 ends an errexit shell
  # on $(<missing) even when || follows, so the helper must not read that way.
  cat > "$script" <<'SH'
set -eu
. "$1/bin/fm-wake-lib.sh"
if fm_read_file_to got "$2/no-such-file"; then printf 'a missing file read as present\n'; fi
SH
  run_everywhere "vanished file read under errexit" "$script" "$TMP_ROOT"
  pass "reading a vanished file returns failure and leaves an errexit shell running"
}

test_lock_release_from_the_trap_of_a_failing_shell() {
  local script="$TMP_ROOT/trap-release.sh"
  # Bash 5.2 gives a bare return reached from a trap the status the shell had
  # before the trap, which once made release believe it did not own the lock.
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
lock=$2/trap-release.lock
(
  fm_lock_try_acquire "$lock" || printf 'lock not acquired\n'
  trap 'fm_lock_release "$lock"' EXIT
  exit 7
)
[ ! -L "$lock" ] || printf 'lock still held after the exit trap released it\n'
rm -rf "$lock" "$lock".owner.* "$lock".steal*
SH
  run_everywhere "lock release from a failing shell's trap" "$script" "$TMP_ROOT"
  pass "a lock is released from the exit trap of a shell that is failing"
}

test_lock_owner_helpers_match_readlink() {
  local script="$TMP_ROOT/lockowner.sh" shim="$TMP_ROOT/readlink-shim" log="$TMP_ROOT/readlink.log" dir="$TMP_ROOT/lockowner"
  mkdir -p "$shim" "$dir"
  cat > "$shim/readlink" <<SH
#!/bin/sh
printf 'readlink\n' >> "$log"
exec $(command -v readlink) "\$@"
SH
  chmod +x "$shim/readlink"
  cat > "$script" <<'SH'
. "$1/bin/fm-wake-lib.sh"
d=$(mktemp -d "$2/run.XXXXXX") shim=$3 log=$4
ref_points() { local a; a=$(readlink "$1" 2>/dev/null) || return 1; [ "$a" = "$2" ]; }
ref_owner() {
  local owner; owner=$(readlink "$1" 2>/dev/null) || return 1
  [ -n "$owner" ] || return 1
  case "$owner" in /*) printf '%s\n' "$owner" ;; *) printf '%s/%s\n' "$(dirname "$1")" "$owner" ;; esac
}
check() {  # <label> <lock> <owner-candidate>
  local want got wrc grc
  ref_points "$2" "$3"; wrc=$?
  fm_lock_points_to_owner "$2" "$3"; grc=$?
  [ "$wrc" = "$grc" ] || printf '%s: points_to_owner %s, readlink compare %s\n' "$1" "$grc" "$wrc"
  want=$(ref_owner "$2"); wrc=$?
  got=$(fm_lock_link_owner "$2"); grc=$?
  [ "$wrc" = "$grc" ] && [ "$want" = "$got" ] || printf '%s: link_owner rc %s/%s text %q/%q\n' "$1" "$wrc" "$grc" "$want" "$got"
}
cd "$d" || exit 1
mkdir -p "$d/state"
lock=$d/state/.a.lock owner=$d/state/.a.lock.owner.AbC123
mkdir "$owner"; ln -s "$owner" "$lock"
check "live lock" "$lock" "$owner"
mkdir "$d/state/.a.lock.owner.Other1"
check "other owner directory" "$lock" "$d/state/.a.lock.owner.Other1"
check "text that names no directory" "$lock" "$d/state/.a.lock.owner.Gone99"
: > "$log"
PATH="$shim:$PATH" fm_lock_points_to_owner "$lock" "$owner" || printf 'live lock not recognized under the shim\n'
PATH="$shim:$PATH" fm_lock_link_owner "$lock" >/dev/null || printf 'live owner not found under the shim\n'
[ ! -s "$log" ] || printf 'a live lock still ran readlink %s time(s)\n' "$(grep -c . "$log")"
lock2=$d/state/.b.lock owner2=$d/state/.b.lock.owner.Zz9
mkdir "$owner2"; ln -s "$owner2" "$lock2"; rmdir "$owner2"
check "dangling lock" "$lock2" "$owner2"
mkdir "$d/state/.c.lock"
check "lock that is a plain directory" "$d/state/.c.lock" "$d/state/.c.lock.owner.X"
check "missing lock" "$d/state/.nope.lock" "$d/state/.nope.lock.owner.X"
foreign=$d/state/foreign; mkdir "$foreign"; ln -s "$foreign" "$d/state/.f.lock"
check "link to a directory that is not an owner" "$d/state/.f.lock" "$foreign"
# A relative link names the same directory: the owner helper reads it as before,
# and the file test (not the link text) now answers points_to_owner.
mkdir "$d/state/.r.lock.owner.Rel1"; ln -s ".r.lock.owner.Rel1" "$d/state/.r.lock"
want=$(ref_owner "$d/state/.r.lock"); got=$(fm_lock_link_owner "$d/state/.r.lock")
[ "$want" = "$got" ] || printf 'relative link owner %q, want %q\n' "$got" "$want"
fm_lock_points_to_owner "$d/state/.r.lock" "$d/state/.r.lock.owner.Rel1" || printf 'relative link not recognized as its owner\n'
SH
  run_everywhere "lock owner helpers" "$script" "$dir" "$shim" "$log"
  pass "lock owner helpers answer like readlink without starting it for a live lock"
}

test_backlog_path_helpers_match_perl_and_byte_validator() {
  local script="$TMP_ROOT/backlog-paths.sh"
  cat > "$script" <<'SH'
. "$1/bin/fm-backlog-transition-lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/canon.XXXXXX") || exit 1
cd "$T" || exit 1
mkdir -p d "sp ace" real/sub
: > d/f; : > "sp ace/g y"
ln -s d ln1; ln -s d/f ln2; ln -s nowhere ln3; ln -s real/sub ln4; ln -s ../d/f real/rel
for c in d d/ d/f d/f/ d/missing missing/x ln1 ln1/ ln1/f ln2 ln3 ln4 ln4/.. ln4/../sub d/../d/f ./d/f d/. d/.. . .. / \
  /tmp "" d//f "sp ace/g y" "sp ace" ln1/missing real/rel "$T/d/f" "$T/ln1" "$T/ln2" "$T/nope" "$T" /etc/hosts /etc/missing-x; do
  want=$(LC_ALL=C perl -MCwd=realpath -e 'my $r = realpath($ARGV[0]); exit 1 unless defined $r; print $r;' "$c" 2>/dev/null); wrc=$?
  got=$(fm_backlog_canonical_existing "$c"); grc=$?
  [ "$want" = "$got" ] && [ "$wrc" = "$grc" ] || printf 'canonical %q: perl rc %s %q, helper rc %s %q\n' "$c" "$wrc" "$want" "$grc" "$got"
done
for b in $(seq 1 255); do
  s=$(printf "\\x$(printf %02x "$b")x")
  for nl in 0 1; do
    old=$(fm_backlog_bytes_of_string "$s"); fm_backlog_control_bytes_valid "$nl" "$old"; orc=$?
    fm_backlog_text_control_free "$nl" "$s"; nrc=$?
    [ "$orc" = "$nrc" ] || printf 'control byte %d (newline allowed %s): bytes test %s, text test %s\n' "$b" "$nl" "$orc" "$nrc"
  done
done
SH
  run_everywhere "backlog path helpers" "$script"
  pass "fm_backlog_canonical_existing and fm_backlog_text_control_free match perl realpath and the byte-value validator"
}

test_status_span_and_latest_line_match_the_perl_readers() {
  local script="$TMP_ROOT/spans.sh" gen="$TMP_ROOT/latest-gen.pl" dir="$TMP_ROOT/spans"
  mkdir -p "$dir"
  cat > "$gen" <<'PL'
# one case per line: skip start hex(text) expected_end hex(expected_line)
srand(7);
my @alpha = ("a","b"," ","\t","\r","\n","\n","\f","\x0b","x","\xa0","\xc3","\x85");
for my $n (1..1500) {
  my $text = join("", map { $alpha[int(rand(@alpha))] } 1..int(rand(14)));
  my $skip = int(rand(2));
  my $start = int(rand(5)) * 7;
  open my $file, "<", \$text or die; binmode $file;
  scalar(<$file>) if $skip;
  my ($latest, $end);
  while (defined(my $line = <$file>)) {
    next unless $line =~ /[^\s]/;
    $line =~ s/[\r\n]+\z//;
    ($latest, $end) = ($line, $start + tell($file));
  }
  my $hex = unpack("H*", $text);
  if (defined $end) { print "$skip $start ${hex}x $end ", unpack("H*", $latest), "x\n"; }
  else { print "$skip $start ${hex}x NONE -\n"; }
}
PL
  cat > "$script" <<'SH'
. "$1/bin/fm-classify-lib.sh"
gen=$2 d=$(mktemp -d "$3/run.XXXXXX")
unhex() { local h=${1%x} out='' i; for ((i = 0; i < ${#h}; i += 2)); do out+="\\x${h:i:2}"; done; printf -v "$2" '%s' ''; [ -z "$out" ] || printf -v "$2" "$out"; }
tohex() { local LC_ALL=C s=$1 out='' i c; for ((i = 0; i < ${#s}; i++)); do printf -v c '%d' "'${s:i:1}"; printf -v c '%02x' $((c & 255)); out+=$c; done; printf '%s' "$out"; }
while read -r skip start hex end linehex; do
  unhex "$hex" text
  if _fm_status_latest_in_span "$text" "$start" "$skip"; then
    got="$_FM_SPAN_LATEST_END $(tohex "$_FM_SPAN_LATEST_LINE")x"
  else
    got="NONE -"
  fi
  [ "$got" = "$end $linehex" ] || printf 'latest line skip=%s start=%s text=%s: got [%s] want [%s]\n' "$skip" "$start" "$hex" "$got" "$end $linehex"
done < <(perl "$gen")
# Native span reads against the perl span reader.
f=$d/log.status
printf 'first line\nsecond line\n\nthird, no newline' > "$f"
size=$(LC_ALL=C wc -c < "$f" | tr -d ' ')
for start in 0 1 5 11 12 30; do
  for length in 1 3 11 $((size - start)); do
    [ "$length" -ge 1 ] && [ $((start + length)) -le "$size" ] || continue
    want=$(_fm_status_read_span "$f" "$start" "$length" | od -An -c)
    _fm_status_span_to got "$f" "$start" "$length" "$size" || { printf 'span %s+%s refused\n' "$start" "$length"; continue; }
    [ "$(printf '%s' "$got" | od -An -c)" = "$want" ] || printf 'span %s+%s differs from the perl reader\n' "$start" "$length"
  done
done
# A span that runs past the file fails, as the perl reader does.
_fm_status_span_to got "$f" 0 $((size + 5)) "$((size + 5))" && printf 'span past the end succeeded\n'
# A file holding a NUL never reads natively: the read comes back short, so the
# perl reader answers and the offsets stay byte offsets.
printf 'ab\0cd\nxy\n' > "$d/nul.status"
nsize=$(LC_ALL=C wc -c < "$d/nul.status" | tr -d ' ')
want=$(_fm_status_read_span "$d/nul.status" 3 4 | od -An -c)
_fm_status_span_to got "$d/nul.status" 3 4 "$nsize" || printf 'NUL file span refused\n'
[ "$(printf '%s' "$got" | od -An -c)" = "$want" ] || printf 'NUL file span shifted off its byte offsets\n'
# A symlink is refused, as O_NOFOLLOW does.
ln -s "$f" "$d/link.status"
_fm_status_span_to got "$d/link.status" 0 3 "$size" && printf 'symlinked status log was read\n'
# An injected reader keeps winning.
reader=$d/reader.sh
printf '#!/usr/bin/env bash\nprintf INJECTED\n' > "$reader"; chmod +x "$reader"
FM_STATUS_SPAN_READER=$reader _fm_status_span_to got "$f" 0 3 "$size"
[ "$got" = INJECTED ] || printf 'injected span reader was bypassed: %q\n' "$got"
SH
  run_everywhere "status span helpers" "$script" "$gen" "$dir"
  pass "status span reads and latest-line parsing match the perl readers byte for byte"
}

test_herdr_journal_and_label_readers_match_commands() {
  local script="$TMP_ROOT/journal-fields.sh" dir="$TMP_ROOT/journal-fields"
  mkdir -p "$dir"
  printf 'version=2\ntask_id=t1\nprojection_id=AbCdEfGhIjKlMnOpQrStUv\nhome=/h\nsession=s\nlabel=a=b=c\nlabel=again\nempty=\nspaced=x y \n' > "$dir/j2"
  printf 'version=1\ntask_id=t1\nprojection_id=AbCdEfGhIjKlMnOpQrStUv' > "$dir/j1-no-newline"
  : > "$dir/empty"
  printf 'worker_label=first\nworker_label=on-last\nother=1\n' > "$dir/m1.meta"
  printf 'worker_label\nx=1\n' > "$dir/m2.meta"
  printf 'worker_label=\nworker_label=z\n' > "$dir/m3.meta"
  printf 'worker_label=a=b\r\n' > "$dir/m4.meta"
  cat > "$script" <<'SH'
. "$1/bin/fm-backend.sh"
fm_backend_source herdr >/dev/null 2>&1
. "$1/bin/fm-worker-label-lib.sh"
d=$2
{
for j in j2 j1-no-newline empty missing; do
  for key in version task_id projection_id label empty spaced absent home; do
    count=$(grep -c "^${key}=" "$d/$j" 2>/dev/null || true)
    if [ "$count" = 1 ]; then want=$(grep "^${key}=" "$d/$j" 2>/dev/null | cut -d= -f2-); wrc=0; else want=; wrc=1; fi
    got=$(fm_backend_herdr_projection_journal_field "$d/$j" "$key"); grc=$?
    [ "$wrc" = "$grc" ] && [ "$want" = "$got" ] || printf 'journal %s %s: rc %s/%s text %q/%q\n' "$j" "$key" "$wrc" "$grc" "$want" "$got"
  done
done
for m in m1 m2 m3 m4 missing; do
  want=$(awk -F= -v key=worker_label '$1 == key { sub(/^[^=]*=/, ""); value = $0 } END { if (value != "") print value }' "$d/$m.meta" 2>/dev/null)
  got=$(fm_worker_label_meta_value "$d/$m.meta" worker_label)
  [ "$want" = "$got" ] || printf 'worker label %s: awk %q, helper %q\n' "$m" "$want" "$got"
done
} 2>/dev/null
SH
  run_everywhere "journal and label readers" "$script" "$dir"
  pass "journal field and worker-label readers match the grep, cut, and awk they replaced"
}

test_driver_report_stamp_matches_awk() {
  local script="$TMP_ROOT/driver-stamp.sh" dir="$TMP_ROOT/driver-stamp"
  mkdir -p "$dir"
  printf 'working [key=captain-driven] [at=1700000000]: x\n' > "$dir/1.status"
  printf 'working [key=captain-driven] [at=1700000000]: x\nworking [key=captain-driven] [at=1700000500]: y\nworking [at=1800000000]: z\n' > "$dir/2.status"
  printf 'working [key=captain-driven] [at=abc] [at=1700000009]: bad then good\n' > "$dir/3.status"
  printf 'working [key=captain-driven] [at=0]: zero\n' > "$dir/4.status"
  printf 'working [key=captain-driven] [at=0001700000000]: leading zeros\n' > "$dir/5.status"
  printf 'working [key=captain-driven]: no stamp\n' > "$dir/6.status"
  printf 'working [key=captain-driven] [at=99999999999999999999]: long\n' > "$dir/7.status"
  printf 'working [key=captain-driven] [at=12\n' > "$dir/8.status"
  printf 'working [key=captain-driven] [at=1700000000]' > "$dir/9.status"
  cat > "$script" <<'SH'
. "$1/bin/fm-driver-lib.sh"
d=$2
for n in 1 2 3 4 5 6 7 8 9; do
  want=$(awk '/\[key=captain-driven\]/ { if (match($0, /\[at=[0-9]+\]/)) { v = substr($0, RSTART + 4, RLENGTH - 5) + 0; if (v > m) m = v } } END { if (m > 0) printf "%d", m }' "$d/$n.status" 2>/dev/null)
  _fm_driver_latest_report_at got "$d/$n.status" || printf 'status %s: reader failed\n' "$n"
  [ "$want" = "$got" ] || printf 'status %s: awk %q, helper %q\n' "$n" "$want" "$got"
done
_fm_driver_latest_report_at got "$d/missing.status" && printf 'a missing log read as success\n'
exit 0
SH
  run_everywhere "driver report stamp" "$script" "$dir"
  pass "the captain-driven report stamp reads exactly as the awk did"
}

test_status_stat_epoch_batches_reads_and_fresh_reads_bypass_it() {
  local script="$TMP_ROOT/epoch.sh" shim="$TMP_ROOT/epoch-stat-shim" log="$TMP_ROOT/epoch-stat.log" dir="$TMP_ROOT/epoch-files"
  mkdir -p "$shim" "$dir"
  cat > "$shim/stat" <<SH
#!/bin/sh
printf 'stat\n' >> "$log"
exec $(command -v stat) "\$@"
SH
  chmod +x "$shim/stat"
  cat > "$script" <<'SH'
PATH="$2:$PATH"
log=$3
d=$(mktemp -d "$4/run.XXXXXX")
. "$1/bin/fm-classify-lib.sh"
printf 'one\n' > "$d/a.status"; printf 'two two\n' > "$d/b.status"; printf 'three\n' > "$d/c.status"
files=("$d/a.status" "$d/b.status" "$d/c.status")
declare_fresh() { _fm_status_stat_fields_fresh "$1"; printf '%s %s %s' "$_FM_STAT_IDENTITY" "$_FM_STAT_SIZE" "$_FM_STAT_MTIME"; }
: > "$log"
_fm_stat_epoch_begin "${files[@]}"
for f in "${files[@]}"; do
  _fm_status_stat_fields "$f" || printf 'epoch read of %s failed\n' "$f"
  got="$_FM_STAT_IDENTITY $_FM_STAT_SIZE $_FM_STAT_MTIME"
  want=$(declare_fresh "$f")
  [ "$got" = "$want" ] || printf 'epoch answer for %s is %q, a fresh stat says %q\n' "${f##*/}" "$got" "$want"
done
size_a=$(_fm_status_file_size "${files[0]}")
[ "$size_a" = 4 ] || printf 'epoch size of a.status is %q, not 4\n' "$size_a"
if [ "$(uname -s)" != Darwin ]; then
  : > "$log"
  _fm_stat_epoch_begin "${files[@]}"
  for _ in 1 2 3; do for f in "${files[@]}"; do _fm_status_stat_fields "$f"; _fm_status_file_size "$f" >/dev/null; done; done
  calls=$(grep -c . "$log" || true)
  [ "$calls" -eq 1 ] || printf 'an epoch over three files read through %s stat execs, not one\n' "$calls"
fi
# A change made after the epoch opened is invisible to the epoch and visible to a fresh read.
_fm_stat_epoch_begin "${files[@]}"
printf 'grown after the epoch\n' >> "${files[0]}"
_fm_status_stat_fields "${files[0]}"; epoch_size=$_FM_STAT_SIZE
_fm_status_stat_fields_fresh "${files[0]}"; fresh_size=$_FM_STAT_SIZE
[ "$epoch_size" = 4 ] && [ "$fresh_size" -gt 4 ] || printf 'epoch size %q, fresh size %q after an append\n' "$epoch_size" "$fresh_size"
# After the epoch closes every read is fresh again.
_fm_stat_epoch_end
_fm_status_stat_fields "${files[0]}"
[ "$_FM_STAT_SIZE" = "$fresh_size" ] || printf 'a read after the epoch ended returned %q, not the fresh %q\n' "$_FM_STAT_SIZE" "$fresh_size"
# A file the batch did not return falls back to a fresh stat, and a missing one fails.
_fm_stat_epoch_begin "${files[1]}"
_fm_status_stat_fields "${files[2]}" || printf 'a file outside the epoch was refused\n'
_fm_status_stat_fields "$d/missing.status" && printf 'a missing file read as success\n'
_fm_stat_epoch_end
# Injected readers bypass epochs entirely.
_fm_stat_epoch_begin "${files[@]}"
[ "$_FM_STAT_EPOCH_N" -eq 3 ] || printf 'an epoch over three files held %s\n' "$_FM_STAT_EPOCH_N"
FM_STATUS_IDENTITY_READER=echo _fm_stat_epoch_begin "${files[@]}"
[ "$_FM_STAT_EPOCH_N" -eq 0 ] || printf 'an injected reader did not bypass the epoch\n'
_fm_stat_epoch_end
# Reads in any order, and repeated reads, each answer from their own file's record.
_fm_stat_epoch_begin "${files[@]}"
for f in "${files[2]}" "${files[0]}" "${files[2]}" "${files[1]}" "${files[1]}" "${files[0]}"; do
  _fm_status_stat_fields "$f"
  got="$_FM_STAT_IDENTITY $_FM_STAT_SIZE $_FM_STAT_MTIME"
  want=$(declare_fresh "$f")
  [ "$got" = "$want" ] || printf 'an out-of-order epoch read of %s is %q, a fresh stat says %q\n' "${f##*/}" "$got" "$want"
done
# Opening a second epoch replaces the first rather than adding to it.
_fm_stat_epoch_begin "${files[1]}"
[ "$_FM_STAT_EPOCH_N" -eq 1 ] || printf 'a second epoch kept %s records of the first\n' "$_FM_STAT_EPOCH_N"
_fm_stat_epoch_end
SH
  run_everywhere "status stat epoch" "$script" "$shim" "$log" "$dir"
  pass "a status stat epoch answers per-file reads from one batched stat, and fresh reads never use it"
}

test_status_log_key_tokens_match_grep_sed_sort() {
  local script="$TMP_ROOT/key-tokens.sh" dir="$TMP_ROOT/key-tokens"
  mkdir -p "$dir"
  printf 'needs-decision [key=one]: q\nresolved [key=one]: a\n' > "$dir/1.status"
  printf 'x [key=a][key=b] [key=a.b-c_d] [key=UPPER9]\n' > "$dir/2.status"
  printf 'bad [key=[key=nested]: still found\n' > "$dir/3.status"
  printf '[key=a b] [key=] [key=ok\n[key=later]' > "$dir/4.status"
  printf '' > "$dir/5.status"
  printf 'no tokens here, only [key and key=x and [key=]\n' > "$dir/6.status"
  printf 'crlf [key=crlf]\r\nnext [key=next]\r\n' > "$dir/7.status"
  printf 'high \xc3\xa9 [key=caf\xc3\xa9] [key=plain]\n' > "$dir/8.status"
  printf '[key=first]\n[key=second]\n[key=first]\n' > "$dir/9.status"
  printf 'tab\t[key=tabbed]\there [key=x]y]\n' > "$dir/10.status"
  printf '[key=a]]][key=b]\n[key=c\n]\n[key=d]\n' > "$dir/11.status"
  cat > "$script" <<'SH'
. "$1/bin/fm-classify-lib.sh"
d=$2
for n in 1 2 3 4 5 6 7 8 9 10 11; do
  want=$(grep -o '\[key=[A-Za-z0-9._-]*\]' "$d/$n.status" 2>/dev/null | sed 's/^\[key=//; s/\]$//' | LC_ALL=C sort -u | sed '/^$/d')
  got=$(status_log_key_tokens "$d/$n.status" | LC_ALL=C sort -u | sed '/^$/d')
  [ "$want" = "$got" ] || printf 'status %s: grep pipeline %q, helper %q\n' "$n" "$want" "$got"
done
[ -z "$(status_log_key_tokens "$d/missing.status")" ] || printf 'a missing log produced tokens\n'
exit 0
SH
  run_everywhere "status log key tokens" "$script" "$dir"
  pass "the status log key token scan finds exactly the tokens the grep, sed, and sort pipeline found"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
else
  fm_test_run \
    test_path_helpers_match_dirname_and_basename \
    test_epoch_helper_matches_date_and_never_forks_more \
    test_epoch_helper_never_reads_behind_the_realtime_clock \
    test_epoch_helper_handles_locale_decimal_separators \
    test_signal_seen_path_and_lock_abs_path_are_unchanged \
    test_recovery_marker_read_accepts_exactly_one_newline \
    test_window_to_task_matches_the_meta_pipeline \
    test_classify_stat_helpers_read_the_kernel_name_once \
    test_status_identity_and_size_read_with_one_stat \
    test_file_read_helper_matches_cat_capture \
    test_file_read_of_a_large_file_is_prompt \
    test_lock_owner_helpers_match_readlink \
    test_file_read_of_a_vanished_file_survives_errexit \
    test_lock_release_from_the_trap_of_a_failing_shell \
    test_backlog_path_helpers_match_perl_and_byte_validator \
    test_status_span_and_latest_line_match_the_perl_readers \
    test_herdr_journal_and_label_readers_match_commands \
    test_driver_report_stamp_matches_awk \
    test_status_stat_epoch_batches_reads_and_fresh_reads_bypass_it \
    test_status_log_key_tokens_match_grep_sed_sort
fi
