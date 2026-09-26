#!/usr/bin/env bash
# Tests for bin/fm-secondmate-context.sh: rendering a secondmate home's trimmed
# always-loaded context from AGENTS.md's secondmate-omit blocks, and the write
# and clear lifecycle of the generated AGENTS.override.md.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-secondmate-context)
CTX="$ROOT/bin/fm-secondmate-context.sh"
GENERATED_PREFIX='<!-- fm-secondmate-context: generated'

make_home() {
  local home=$1
  mkdir -p "$home/state"
  printf 'sm-test\n' >"$home/.fm-secondmate-home"
  cp "$ROOT/AGENTS.md" "$home/AGENTS.md"
}

test_render_of_the_real_contract_omits_only_marked_blocks() {
  local out status
  out=$("$CTX" render "$ROOT/AGENTS.md")
  status=$?
  expect_code 0 "$status" "rendering the tracked AGENTS.md"
  assert_equals "$GENERATED_PREFIX" "${out:0:${#GENERATED_PREFIX}}" "rendered context does not start with the generated header"
  assert_not_contains "$out" "secondmate-omit" "rendered context leaked an omit marker"
  # Omitted: the home file tree, the away stub, self-update, and Relay bodies.
  assert_not_contains "$out" "sub-supervisor internals; never touch" "the home file tree was not omitted"
  assert_not_contains "$out" "Every current daemon injection uses the \`away-supervisor\` kind" "the away-mode stub body was not omitted"
  assert_not_contains "$out" "load the \`/updatefirstmate\` skill" "the self-update body was not omitted"
  assert_not_contains "$out" "Relay ships inert" "the Relay body was not omitted"
  # Kept: every heading, the hard rules, and a pointer where each block was.
  assert_contains "$out" "## 14. Relay" "a section heading was dropped"
  assert_contains "$out" "### Away-mode and quiet-mode stub" "the away-mode heading was dropped"
  assert_contains "$out" "**Never merge a PR without the captain's explicit word.**" "a hard rule was dropped"
  assert_contains "$out" "\`state/.afk-contract\` or \`state/.afk\` exists" "the away-mode pointer lost its trigger"
  assert_equals "$(grep -c '^<!-- secondmate-omit: ' "$ROOT/AGENTS.md")" \
    "$(printf '%s\n' "$out" | grep -c '^> Omitted from secondmate context')" "expected one pointer per omitted block"
  assert_contains "$out" "\`AGENTS.md\` remains the complete authority" "the authority note is missing"
  [ "${#out}" -lt $(($(wc -c <"$ROOT/AGENTS.md") * 8 / 10)) ] ||
    fail "rendered context is not at least 20% smaller than AGENTS.md"
  pass "render keeps the contract and replaces only the marked primary-only blocks"
}

test_render_refuses_malformed_or_absent_markers() {
  local f status
  f="$TMP_ROOT/bad.md"
  printf '# T\n<!-- secondmate-omit: a -->\n<!-- secondmate-omit: b -->\n<!-- /secondmate-omit -->\n' >"$f"
  "$CTX" render "$f" >/dev/null 2>&1
  status=$?
  expect_code 2 "$status" "nested marker"
  printf '# T\n<!-- /secondmate-omit -->\n' >"$f"
  "$CTX" render "$f" >/dev/null 2>&1
  status=$?
  expect_code 2 "$status" "stray end marker"
  printf '# T\n<!-- secondmate-omit: a -->\nbody\n' >"$f"
  "$CTX" render "$f" >/dev/null 2>&1
  status=$?
  expect_code 2 "$status" "unterminated block"
  printf '# T\nbody\n' >"$f"
  "$CTX" render "$f" >/dev/null 2>&1
  status=$?
  expect_code 3 "$status" "no markers"
  pass "render refuses nested, stray, unterminated, and absent markers"
}

test_write_regenerates_and_clear_removes_the_generated_file() {
  local home out status
  home="$TMP_ROOT/home-write"
  make_home "$home"
  out=$("$CTX" write "$home")
  status=$?
  expect_code 0 "$status" "write into a seeded home"
  assert_equals "$(cd "$home" && pwd -P)/AGENTS.override.md" "$out" "write did not print the generated path"
  cmp -s <("$CTX" render "$home/AGENTS.md") "$home/AGENTS.override.md" || fail "written file differs from render"
  # A second write after the contract changes refreshes it in place.
  printf '\nFresh line.\n' >>"$home/AGENTS.md"
  "$CTX" write "$home" >/dev/null || fail "rewrite failed"
  assert_grep "Fresh line." "$home/AGENTS.override.md" "rewrite did not pick up the changed contract"
  assert_equals "" "$(find "$home" -name '.AGENTS.override.md.tmp.*')" "write left a temporary file behind"
  "$CTX" clear "$home" || fail "clear of a generated file failed"
  assert_absent "$home/AGENTS.override.md" "clear left the generated file"
  pass "write regenerates the context on every call and clear removes it"
}

test_failed_render_removes_a_stale_generated_file() {
  local home status
  home="$TMP_ROOT/home-stale"
  make_home "$home"
  "$CTX" write "$home" >/dev/null || fail "initial write failed"
  printf '# Firstmate\nno markers here\n' >"$home/AGENTS.md"
  "$CTX" write "$home" >/dev/null 2>&1
  status=$?
  expect_code 3 "$status" "write from an unmarked contract"
  assert_absent "$home/AGENTS.override.md" "a stale generated copy survived a failed render"
  pass "a failed render removes the stale copy so the full contract loads"
}

test_foreign_override_and_unseeded_home_are_never_touched() {
  local home status
  home="$TMP_ROOT/home-foreign"
  make_home "$home"
  printf 'hand-written\n' >"$home/AGENTS.override.md"
  "$CTX" write "$home" >/dev/null 2>&1
  status=$?
  expect_code 1 "$status" "write over a foreign file"
  "$CTX" clear "$home" >/dev/null 2>&1
  status=$?
  expect_code 1 "$status" "clear of a foreign file"
  assert_equals "hand-written" "$(cat "$home/AGENTS.override.md")" "a foreign AGENTS.override.md was modified"
  home="$TMP_ROOT/primary-home"
  mkdir -p "$home"
  cp "$ROOT/AGENTS.md" "$home/AGENTS.md"
  "$CTX" write "$home" >/dev/null 2>&1
  status=$?
  expect_code 1 "$status" "write into a home without the secondmate marker"
  assert_absent "$home/AGENTS.override.md" "a primary home received a secondmate context"
  pass "a foreign override and a primary home are refused untouched"
}

test_git_home_must_ignore_the_generated_file() {
  local home status
  home="$TMP_ROOT/home-git"
  make_home "$home"
  git -C "$home" init -q
  "$CTX" write "$home" >/dev/null 2>&1
  status=$?
  expect_code 1 "$status" "write into a checkout that does not ignore the file"
  assert_absent "$home/AGENTS.override.md" "the generated file would dirty the home checkout"
  printf '/AGENTS.override.md\n' >"$home/.gitignore"
  "$CTX" write "$home" >/dev/null || fail "write into an ignoring checkout failed"
  assert_equals "" "$(git -C "$home" status --porcelain --untracked-files=all -- AGENTS.override.md)" "the generated file shows in git status"
  pass "a git home only receives the file when its checkout ignores it"
}

test_render_of_the_real_contract_omits_only_marked_blocks
test_render_refuses_malformed_or_absent_markers
test_write_regenerates_and_clear_removes_the_generated_file
test_failed_render_removes_a_stale_generated_file
test_foreign_override_and_unseeded_home_are_never_touched
test_git_home_must_ignore_the_generated_file

echo "# all fm-secondmate-context tests passed"
