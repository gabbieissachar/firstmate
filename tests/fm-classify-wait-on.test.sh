#!/usr/bin/env bash
# tests/fm-classify-wait-on.test.sh - the optional "[on=<who>]" tag on a
# `paused:` status line (bin/fm-classify-lib.sh status_line_wait_on). The tag
# names who or what a declared wait is on. It is read like the other bracket
# tags, and a line carrying it must classify exactly like the same line without
# it, so these cases drive the real classifier functions over both spellings.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-classify-lib.sh"

test_the_accessor_reads_each_documented_value() {
  local who line
  for who in stakeholder partner system 2026-11-20; do
    line="paused [on=$who] [at=1788576000]: waiting for the vendor"
    assert_equals "$who" "$(status_line_wait_on "$line")" "[on=$who] was not read"
    line="paused [at=1788576000] [on=$who]: waiting for the vendor"
    assert_equals "$who" "$(status_line_wait_on "$line")" "[on=$who] after the stamp was not read"
    line="paused [on=$who]: waiting for the vendor"
    assert_equals "$who" "$(status_line_wait_on "$line")" "[on=$who] without a stamp was not read"
  done
  pass "status_line_wait_on reads stakeholder, partner, system and a date in any tag order"
}

test_the_accessor_reports_nothing_for_anything_else() {
  status_line_wait_on 'paused [at=1788576000]: waiting for the vendor' && fail "an untagged pause read as tagged"
  status_line_wait_on 'paused [on=someone] [at=1788576000]: waiting' && fail "an unknown value was accepted"
  status_line_wait_on 'paused [on=2026-13-45x]: waiting' && fail "a malformed date was accepted"
  status_line_wait_on 'paused [on=partner] [on=system]: waiting' && fail "a duplicate tag was accepted"
  status_line_wait_on 'paused [on=]: waiting' && fail "an empty value was accepted"
  status_line_wait_on 'blocked [on=partner]: need help' && fail "a blocked line read as a tagged wait"
  status_line_wait_on 'working [on=system]: building' && fail "a working line read as a tagged wait"
  status_line_wait_on 'paused: the note mentions [on=partner] in prose' && fail "a tag inside the note was read"
  status_line_wait_on '' && fail "an empty line read as tagged"
  pass "status_line_wait_on reports nothing for untagged, invalid, duplicate, non-pause and note-text tags"
}

test_a_tagged_line_classifies_like_the_untagged_one() {
  local plain tagged who until_plain until_tagged
  for who in stakeholder partner system 2026-11-20; do
    plain='paused [at=1788576000]: waiting for the vendor until 2026-11-08T09:30Z'
    tagged="paused [on=$who] [at=1788576000]: waiting for the vendor until 2026-11-08T09:30Z"
    assert_equals "$(status_line_verb "$plain")" "$(status_line_verb "$tagged")" "[on=$who] changed the verb"
    assert_equals "$(status_line_note "$plain")" "$(status_line_note "$tagged")" "[on=$who] changed the note"
    assert_equals "$(status_line_at_epoch "$plain")" "$(status_line_at_epoch "$tagged")" "[on=$who] changed the stamp"
    until_plain=$(status_paused_until "$plain") || fail "the plain pause lost its until time"
    until_tagged=$(status_paused_until "$tagged") || fail "[on=$who] hid the until time"
    assert_equals "$until_plain" "$until_tagged" "[on=$who] changed the until time"
    status_is_paused "$tagged" || fail "[on=$who] stopped the line reading as a pause"
    status_is_paused_or_captain_held "$tagged" || fail "[on=$who] stopped the line reading as a declared wait"
    assert_equals "$(_fm_decision_key "$plain")" "$(_fm_decision_key "$tagged")" "[on=$who] changed the decision key"
  done
  plain='paused [key=vendor-keys] [at=1788576000]: waiting'
  tagged='paused [on=partner] [key=vendor-keys] [at=1788576000]: waiting'
  assert_equals vendor-keys "$(_fm_decision_key "$tagged")" "[on=...] hid the stated key"
  assert_equals "$(status_line_verb "$plain")" "$(status_line_verb "$tagged")" "[on=...] changed the verb beside a key"
  status_is_paused 'blocked [on=partner]: need help' && fail "[on=...] made a blocked line read as a pause"
  pass "a line carrying [on=...] classifies exactly like the same line without it"
}

test_the_tag_does_not_change_the_open_decision_fold() {
  local dir
  dir=$(fm_test_tmproot fm-classify-wait-on-fold)
  printf '%s\n' \
    'needs-decision [key=pick]: choose a vendor' \
    'paused [on=stakeholder] [at=1788576000]: waiting for the pick' \
    > "$dir/tagged.status"
  printf '%s\n' \
    'needs-decision [key=pick]: choose a vendor' \
    'paused [at=1788576000]: waiting for the pick' \
    > "$dir/plain.status"
  assert_equals "$(status_open_decisions "$dir/plain.status")" "$(status_open_decisions "$dir/tagged.status")" \
    "[on=...] changed what the open-decision fold reports"
  pass "the open-decision fold reads a tagged pause like an untagged one"
}

fm_test_run \
  test_the_accessor_reads_each_documented_value \
  test_the_accessor_reports_nothing_for_anything_else \
  test_a_tagged_line_classifies_like_the_untagged_one \
  test_the_tag_does_not_change_the_open_decision_fold
