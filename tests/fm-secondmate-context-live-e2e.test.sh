#!/usr/bin/env bash
# Live guard: each installed harness that a secondmate launch points at the
# generated AGENTS.override.md (bin/fm-secondmate-context.sh) really loads that
# trimmed copy instead of the full AGENTS.md from a secondmate home, and really
# hides the skills marked secondmate: omit from its skills list while keeping
# the rest.
#
# Pi and Codex are checked token-free and run by default wherever installed:
# Pi through its own installed context-file loader, Codex through
# `codex debug prompt-input`, which renders the model-visible instructions
# without a model call. Claude has no offline renderer, so its check submits
# one short prompt and stays opt-in (FM_LIVE_SECONDMATE_CONTEXT_CLAUDE=1 or
# FM_LIVE=1). Each case also proves its control: without the generated file the
# same harness loads the full contract, so a pass cannot be vacuous.
# FM_LIVE_SECONDMATE_CONTEXT=1 makes an absent Pi or Codex a failure.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_LIVE_SECONDMATE_CONTEXT

TMP_ROOT=$(fm_test_tmproot fm-secondmate-context-live)
HOME_FIX="$TMP_ROOT/secondmate-home"
FULL_ONLY='sub-supervisor internals; never touch'
TRIM_ONLY='Omitted from secondmate context'
# One primary-only skill that must leave the list and one kept skill that must
# stay; the control arms prove both are listed without the trim.
HIDDEN_SKILL=afk
KEPT_SKILL=stow
CHECKED=0
REQUIRED=${FM_LIVE_SECONDMATE_CONTEXT:-${FM_LIVE:-}}

mkdir -p "$HOME_FIX/state"
cp "$ROOT/AGENTS.md" "$ROOT/CLAUDE.md" "$ROOT/.gitignore" "$HOME_FIX/"
mkdir -p "$HOME_FIX/.agents" "$HOME_FIX/.claude"
cp -R "$ROOT/.agents/skills" "$HOME_FIX/.agents/skills"
ln -s ../.agents/skills "$HOME_FIX/.claude/skills"
printf 'sm-live\n' >"$HOME_FIX/.fm-secondmate-home"
git -C "$HOME_FIX" init -q
HOME_FIX=$(cd "$HOME_FIX" && pwd -P)
"$ROOT/bin/fm-secondmate-context.sh" skills "$HOME_FIX" | grep -qx "$HIDDEN_SKILL" ||
  fail "$HIDDEN_SKILL is no longer marked secondmate: omit; pick another hidden skill for this guard"
! "$ROOT/bin/fm-secondmate-context.sh" skills "$HOME_FIX" | grep -qx "$KEPT_SKILL" ||
  fail "$KEPT_SKILL is now marked secondmate: omit; pick another kept skill for this guard"

with_override() {
  "$ROOT/bin/fm-secondmate-context.sh" write "$HOME_FIX" >/dev/null ||
    fail "could not generate the secondmate context"
}
without_override() {
  "$ROOT/bin/fm-secondmate-context.sh" clear "$HOME_FIX" || fail "could not clear the secondmate context"
}

absent() {
  if [ "$REQUIRED" = 1 ]; then
    fail "$1 was requested but is not installed"
  fi
  printf '# %s not installed; not verified on this machine\n' "$1"
}

pi_package_root() {
  local bin dir
  bin=$(command -v pi) || return 1
  dir=$(cd "$(dirname "$bin")" && pwd -P)
  bin=$(readlink "$bin" 2>/dev/null || true)
  [ -n "$bin" ] && case "$bin" in /*) dir=$(dirname "$bin") ;; *) dir=$(cd "$dir/$(dirname "$bin")" && pwd -P) ;; esac
  while [ "$dir" != / ]; do
    [ -f "$dir/dist/core/resource-loader.js" ] && { printf '%s\n' "$dir"; return 0; }
    dir=$(dirname "$dir")
  done
  return 1
}

# Pi's own resource loader with the project trusted, as a secondmate home is:
# one "<name>" line per listed skill after a leading blank line, then the
# skills prompt section length. HOME is emptied so the operator's own user
# skills stay out of the list and the printed size is the home's alone.
pi_skills() {
  mkdir -p "$TMP_ROOT/empty-home"
  HOME="$TMP_ROOT/empty-home" node --input-type=module -e '
    const [root, cwd, agentDir] = process.argv.slice(1);
    const { DefaultResourceLoader } = await import(root + "/dist/core/resource-loader.js");
    const { SettingsManager } = await import(root + "/dist/core/settings-manager.js");
    const { formatSkillsForPrompt } = await import(root + "/dist/core/skills.js");
    const settingsManager = SettingsManager.inMemory({}, { projectTrusted: true });
    const loader = new DefaultResourceLoader({ cwd, agentDir, settingsManager, noExtensions: true });
    await loader.reload();
    const { skills } = loader.getSkills();
    process.stdout.write("\n");
    for (const s of skills) process.stdout.write(s.name + "\n");
    process.stdout.write("skills-section-chars=" + formatSkillsForPrompt(skills).length + "\n");
  ' "$1" "$HOME_FIX" "$TMP_ROOT/empty-agent-dir"
}

pi_context() {
  node --input-type=module -e '
    const [root, cwd, agentDir] = process.argv.slice(1);
    const { loadProjectContextFiles } = await import(root + "/dist/core/resource-loader.js");
    for (const f of loadProjectContextFiles({ cwd, agentDir })) process.stdout.write(f.path + "\n" + f.content);
  ' "$1" "$HOME_FIX" "$TMP_ROOT/empty-agent-dir"
}

check_pi() {
  local root out version
  if ! command -v pi >/dev/null 2>&1; then
    absent pi
    return
  fi
  root=$(pi_package_root) || fail "pi is installed but its package root (dist/core/resource-loader.js) was not found"
  version=$(pi --version 2>/dev/null | head -1)
  mkdir -p "$TMP_ROOT/empty-agent-dir"
  without_override
  out=$(pi_context "$root") || fail "pi $version context loader failed"
  assert_contains "$out" "$FULL_ONLY" "pi $version control: the full contract did not load without the generated file"
  with_override
  out=$(pi_context "$root") || fail "pi $version context loader failed"
  assert_contains "$out" "$HOME_FIX/AGENTS.override.md" "pi $version did not load AGENTS.override.md"
  assert_contains "$out" "$TRIM_ONLY" "pi $version did not load the trimmed context"
  assert_not_contains "$out" "$FULL_ONLY" "pi $version still loaded the full contract beside the trimmed one"
  printf '# pi %s: loads AGENTS.override.md in place of AGENTS.md\n' "$version"
  without_override
  out=$(pi_skills "$root") || fail "pi $version skill loader failed"
  assert_contains "$out" $'\n'"$HIDDEN_SKILL"$'\n' "pi $version control: $HIDDEN_SKILL was not listed without the trim"
  printf '# pi %s: without the trim, %s\n' "$version" "$(printf '%s\n' "$out" | tail -1)"
  with_override
  out=$(pi_skills "$root") || fail "pi $version skill loader failed"
  assert_not_contains "$out" $'\n'"$HIDDEN_SKILL"$'\n' "pi $version still listed $HIDDEN_SKILL in a secondmate home"
  assert_contains "$out" $'\n'"$KEPT_SKILL"$'\n' "pi $version dropped $KEPT_SKILL, which a secondmate uses"
  printf '# pi %s: hides secondmate-omitted skills, %s\n' "$version" "$(printf '%s\n' "$out" | tail -1)"
  CHECKED=$((CHECKED + 1))
}

codex_prompt() {
  (cd "$HOME_FIX" && codex "$@" debug prompt-input "hi" 2>&1)
}

# The same -c override bin/fm-spawn.sh gives a codex secondmate.
codex_skills_flag() {
  local name entries=
  while IFS= read -r name; do
    entries="$entries${entries:+,}{path=\"$HOME_FIX/.agents/skills/$name/SKILL.md\",enabled=false}"
  done < <("$ROOT/bin/fm-secondmate-context.sh" skills "$HOME_FIX")
  printf 'skills.config=[%s]' "$entries"
}

check_codex() {
  local out version
  if ! command -v codex >/dev/null 2>&1; then
    absent codex
    return
  fi
  version=$(codex --version 2>/dev/null | head -1)
  without_override
  out=$(codex_prompt) || fail "$version prompt-input render failed"$'\n'"$out"
  assert_contains "$out" "$FULL_ONLY" "$version control: the full contract did not load without the generated file"
  with_override
  out=$(codex_prompt) || fail "$version prompt-input render failed"$'\n'"$out"
  assert_contains "$out" "$TRIM_ONLY" "$version did not load the trimmed context"
  assert_not_contains "$out" "$FULL_ONLY" "$version still loaded the full contract beside the trimmed one"
  printf '# %s: loads AGENTS.override.md in place of AGENTS.md\n' "$version"
  assert_contains "$out" "- $HIDDEN_SKILL: " "$version control: $HIDDEN_SKILL was not listed without the skills override"
  out=$(codex_prompt -c "$(codex_skills_flag)") || fail "$version prompt-input render failed"$'\n'"$out"
  assert_not_contains "$out" "- $HIDDEN_SKILL: " "$version still listed $HIDDEN_SKILL under the skills override"
  assert_contains "$out" "- $KEPT_SKILL: " "$version dropped $KEPT_SKILL, which a secondmate uses"
  printf '# %s: hides secondmate-omitted skills under the skills.config override\n' "$version"
  CHECKED=$((CHECKED + 1))
}

# The same flag shape bin/fm-spawn.sh gives a claude secondmate. Two sentinels
# distinguish the files, because the model can only report what it was given.
claude_words() {
  local extra=("$@")
  (cd "$HOME_FIX" && claude -p --model haiku "${extra[@]}" \
    "List every sentinel word of the form SENTINEL-<WORD> that appears anywhere in your instructions or context. Reply with just those words, comma separated, or NONE." 2>&1)
}

claude_skills() {
  local extra=("$@")
  (cd "$HOME_FIX" && claude -p --model haiku "${extra[@]}" \
    "List the name of every skill your Skill tool offers you, comma separated, and nothing else." 2>&1)
}

# The same skillOverrides entries bin/fm-spawn.sh gives a claude secondmate.
claude_skill_overrides() {
  "$ROOT/bin/fm-secondmate-context.sh" skills "$HOME_FIX" |
    awk '{ printf "%s\"%s\":\"user-invocable-only\"", (NR > 1 ? "," : ""), $0 }'
}

check_claude() {
  local out version
  case "${FM_LIVE_SECONDMATE_CONTEXT_CLAUDE:-${FM_LIVE:-}}" in
  1) ;;
  *)
    printf '# claude check is opt-in (submits a prompt); set FM_LIVE_SECONDMATE_CONTEXT_CLAUDE=1 to run\n'
    return
    ;;
  esac
  command -v claude >/dev/null 2>&1 || fail "claude was requested but is not installed"
  version=$(claude --version 2>/dev/null | head -1)
  # Rendered first, so only AGENTS.md carries ZEBRA and only the copy OTTER.
  with_override
  printf '\nSENTINEL-ZEBRA marks the full contract.\n' >>"$HOME_FIX/AGENTS.md"
  printf '\nSENTINEL-OTTER marks the trimmed contract.\n' >>"$HOME_FIX/AGENTS.override.md"
  out=$(claude_words)
  assert_contains "$out" "SENTINEL-ZEBRA" "claude $version control: the full contract did not load by default"
  out=$(claude_words --settings "{\"claudeMdExcludes\":[\"$HOME_FIX/CLAUDE.md\",\"$HOME_FIX/AGENTS.md\"]}" \
    --append-system-prompt-file "$HOME_FIX/AGENTS.override.md")
  assert_contains "$out" "SENTINEL-OTTER" "claude $version did not load the trimmed context"
  assert_not_contains "$out" "SENTINEL-ZEBRA" "claude $version still loaded the full contract"
  printf '# claude %s: excludes CLAUDE.md and AGENTS.md and loads the appended trimmed context\n' "$version"
  out=$(claude_skills)
  assert_contains "$out" "$HIDDEN_SKILL" "claude $version control: $HIDDEN_SKILL was not listed without skillOverrides"
  out=$(claude_skills --settings "{\"skillOverrides\":{$(claude_skill_overrides)}}")
  assert_not_contains "$out" "$HIDDEN_SKILL" "claude $version still listed $HIDDEN_SKILL under skillOverrides"
  assert_contains "$out" "$KEPT_SKILL" "claude $version dropped $KEPT_SKILL, which a secondmate uses"
  printf '# claude %s: hides secondmate-omitted skills under skillOverrides\n' "$version"
  CHECKED=$((CHECKED + 1))
}

check_pi
check_codex
check_claude

[ "$CHECKED" -gt 0 ] || fail "no installed harness was checked"
pass "every checked harness loads the trimmed secondmate context and skills list in place of the full ones ($CHECKED checked)"
echo "# all fm-secondmate-context-live-e2e tests passed"
