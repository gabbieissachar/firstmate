#!/usr/bin/env bash
# Tests for bin/fm-secondmate-context.sh: rendering a secondmate home's trimmed
# always-loaded context from AGENTS.md's secondmate-omit blocks, listing the
# skills marked secondmate: omit, and the write and clear lifecycle of the
# generated AGENTS.override.md and .agents/skills/.fdignore.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-secondmate-context)
CTX="$ROOT/bin/fm-secondmate-context.sh"
GENERATED_PREFIX='<!-- fm-secondmate-context: generated'
SKILLS_PREFIX='# fm-secondmate-context: generated'

make_home() {
  local home=$1
  mkdir -p "$home/state"
  printf 'sm-test\n' >"$home/.fm-secondmate-home"
  cp "$ROOT/AGENTS.md" "$home/AGENTS.md"
}

# A skill directory with the given frontmatter lines between the delimiters.
make_skill() {
  local dir=$1 name=$2
  shift 2
  mkdir -p "$dir/.agents/skills/$name"
  { printf -- '---\nname: %s\ndescription: test skill\n' "$name"; printf '%s\n' "$@"; printf -- '---\n\n# %s\n' "$name"; } \
    >"$dir/.agents/skills/$name/SKILL.md"
}

# A home with one omitted and one kept skill.
make_home_with_skills() {
  local home=$1
  make_home "$home"
  make_skill "$home" gone 'metadata:' '  internal: true' '  secondmate: omit'
  make_skill "$home" kept 'metadata:' '  internal: true'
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

test_skills_lists_only_frontmatter_metadata_marks() {
  local dir out
  dir="$TMP_ROOT/skills-parse"
  make_skill "$dir" b-omit 'user-invocable: false' 'metadata:' '  secondmate: omit' '  internal: true'
  make_skill "$dir" a-omit 'metadata:' '  internal: true' '  secondmate: omit'
  make_skill "$dir" kept 'metadata:' '  internal: true'
  make_skill "$dir" top-level-key 'secondmate: omit'
  make_skill "$dir" other-value 'metadata:' '  secondmate: keep'
  make_skill "$dir" body-only 'metadata:' '  internal: true'
  printf '\nmetadata:\n  secondmate: omit\n' >>"$dir/.agents/skills/body-only/SKILL.md"
  out=$("$CTX" skills "$dir") || fail "skills failed on a skills tree"
  assert_equals $'a-omit\nb-omit' "$out" "skills did not list exactly the metadata-marked skills, sorted"
  out=$("$CTX" skills "$TMP_ROOT") || fail "skills failed on a directory without skills"
  assert_equals "" "$out" "a directory without skills listed some"
  pass "skills lists only skills whose frontmatter metadata marks secondmate: omit"
}

test_render_names_the_hidden_skills() {
  local home out
  home="$TMP_ROOT/home-render-skills"
  make_home_with_skills "$home"
  out=$("$CTX" render "$home/AGENTS.md") || fail "render failed"
  assert_contains "$out" "hidden from this secondmate's skills list: \`gone\`." "render did not name the hidden skill"
  assert_contains "$out" "\`.agents/skills/<name>/SKILL.md\`" "render did not say where a hidden skill stays readable"
  make_home "$TMP_ROOT/home-render-plain"
  out=$("$CTX" render "$TMP_ROOT/home-render-plain/AGENTS.md") || fail "render failed"
  assert_not_contains "$out" "hidden from this secondmate's skills list" "render named hidden skills in a home without any"
  pass "render names the hidden skills only when some are marked"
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

test_write_maintains_and_clear_removes_the_skills_trim() {
  local home ignore status
  home="$TMP_ROOT/home-skills"
  make_home_with_skills "$home"
  ignore="$home/.agents/skills/.fdignore"
  "$CTX" write "$home" >/dev/null || fail "write failed"
  assert_equals "$SKILLS_PREFIX" "$(head -c ${#SKILLS_PREFIX} "$ignore")" "the skills trim lacks its generated header"
  assert_equals "/gone/" "$(sed 1d "$ignore")" "the skills trim does not list exactly the omitted skill"
  # Unmarking the skill removes the generated trim on the next write.
  make_skill "$home" gone 'metadata:' '  internal: true'
  "$CTX" write "$home" >/dev/null || fail "rewrite failed"
  assert_absent "$ignore" "a skills trim with nothing to omit survived"
  make_skill "$home" gone 'metadata:' '  secondmate: omit'
  "$CTX" write "$home" >/dev/null || fail "rewrite failed"
  "$CTX" clear "$home" || fail "clear failed"
  assert_absent "$ignore" "clear left the skills trim"
  # A failed render clears the skills trim together with the context.
  "$CTX" write "$home" >/dev/null || fail "rewrite failed"
  printf '# Firstmate\nno markers here\n' >"$home/AGENTS.md"
  "$CTX" write "$home" >/dev/null 2>&1
  status=$?
  expect_code 3 "$status" "write from an unmarked contract"
  assert_absent "$ignore" "a skills trim survived a failed render"
  pass "write maintains the skills trim and clear or a failed render removes it"
}

test_foreign_skills_ignore_is_left_alone_without_failing() {
  local home out status
  home="$TMP_ROOT/home-skills-foreign"
  make_home_with_skills "$home"
  printf 'hand-written\n' >"$home/.agents/skills/.fdignore"
  out=$("$CTX" write "$home" 2>&1)
  status=$?
  expect_code 0 "$status" "write beside a foreign skills ignore file"
  assert_contains "$out" "Pi lists every skill" "the skipped skills trim was silent"
  assert_present "$home/AGENTS.override.md" "a foreign skills ignore file blocked the trimmed context"
  "$CTX" clear "$home" >/dev/null 2>&1
  status=$?
  expect_code 1 "$status" "clear beside a foreign skills ignore file"
  assert_absent "$home/AGENTS.override.md" "clear kept the generated context beside a foreign skills ignore file"
  assert_equals "hand-written" "$(cat "$home/.agents/skills/.fdignore")" "a foreign skills ignore file was modified"
  pass "a foreign skills ignore file is never touched and never blocks the context"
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

test_git_home_must_ignore_the_skills_trim() {
  local home out
  home="$TMP_ROOT/home-git-skills"
  make_home_with_skills "$home"
  git -C "$home" init -q
  printf '/AGENTS.override.md\n' >"$home/.gitignore"
  out=$("$CTX" write "$home" 2>&1) || fail "write into a checkout ignoring only the context failed"
  assert_contains "$out" "does not ignore .agents/skills/.fdignore" "the skipped skills trim was silent"
  assert_present "$home/AGENTS.override.md" "an unignored skills trim blocked the trimmed context"
  assert_absent "$home/.agents/skills/.fdignore" "the skills trim would dirty the home checkout"
  cp "$ROOT/.gitignore" "$home/.gitignore"
  "$CTX" write "$home" >/dev/null || fail "write into a checkout with the tracked .gitignore failed"
  assert_present "$home/.agents/skills/.fdignore" "the tracked .gitignore does not admit the skills trim"
  assert_equals "" "$(git -C "$home" status --porcelain --untracked-files=all -- AGENTS.override.md .agents/skills/.fdignore)" \
    "a generated file shows in git status under the tracked .gitignore"
  pass "a git home only receives the skills trim when its checkout ignores it"
}

test_render_of_the_real_contract_omits_only_marked_blocks
test_skills_lists_only_frontmatter_metadata_marks
test_render_names_the_hidden_skills
test_render_refuses_malformed_or_absent_markers
test_write_regenerates_and_clear_removes_the_generated_file
test_failed_render_removes_a_stale_generated_file
test_foreign_override_and_unseeded_home_are_never_touched
test_write_maintains_and_clear_removes_the_skills_trim
test_foreign_skills_ignore_is_left_alone_without_failing
test_git_home_must_ignore_the_generated_file
test_git_home_must_ignore_the_skills_trim

echo "# all fm-secondmate-context tests passed"
