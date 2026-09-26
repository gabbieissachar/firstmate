#!/usr/bin/env bash
# Live guard: each installed harness that a secondmate launch points at the
# generated AGENTS.override.md (bin/fm-secondmate-context.sh) really loads that
# trimmed copy instead of the full AGENTS.md from a secondmate home.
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
CHECKED=0
REQUIRED=${FM_LIVE_SECONDMATE_CONTEXT:-${FM_LIVE:-}}

mkdir -p "$HOME_FIX/state"
cp "$ROOT/AGENTS.md" "$ROOT/CLAUDE.md" "$HOME_FIX/"
printf 'sm-live\n' >"$HOME_FIX/.fm-secondmate-home"
git -C "$HOME_FIX" init -q
printf '/AGENTS.override.md\n' >"$HOME_FIX/.gitignore"
HOME_FIX=$(cd "$HOME_FIX" && pwd -P)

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
  CHECKED=$((CHECKED + 1))
}

codex_prompt() {
  (cd "$HOME_FIX" && codex debug prompt-input "hi" 2>&1)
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
  CHECKED=$((CHECKED + 1))
}

# The same flag shape bin/fm-spawn.sh gives a claude secondmate. Two sentinels
# distinguish the files, because the model can only report what it was given.
claude_words() {
  local extra=("$@")
  (cd "$HOME_FIX" && claude -p --model haiku "${extra[@]}" \
    "List every sentinel word of the form SENTINEL-<WORD> that appears anywhere in your instructions or context. Reply with just those words, comma separated, or NONE." 2>&1)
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
  CHECKED=$((CHECKED + 1))
}

check_pi
check_codex
check_claude

[ "$CHECKED" -gt 0 ] || fail "no installed harness was checked"
pass "every checked harness loads the trimmed secondmate context in place of the full contract ($CHECKED checked)"
echo "# all fm-secondmate-context-live-e2e tests passed"
