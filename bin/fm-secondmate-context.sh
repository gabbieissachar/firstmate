#!/usr/bin/env bash
# Render and maintain a secondmate home's always-loaded context file and the
# secondmate trim of its skills list.
# Usage: fm-secondmate-context.sh render <agents-md>
#        fm-secondmate-context.sh skills <home>
#        fm-secondmate-context.sh write <secondmate-home>
#        fm-secondmate-context.sh clear <secondmate-home>
#
# A secondmate runs from a full firstmate checkout, so a harness that discovers
# context files from its working directory would otherwise load the whole
# primary supervisor contract into every turn. AGENTS.md marks primary-only
# blocks with a pair of whole-line HTML comments:
#   <!-- secondmate-omit: <one-sentence description and trigger> -->
#   ...block...
#   <!-- /secondmate-omit -->
# `render` prints AGENTS.md with each marked block replaced by a one-line
# pointer naming what was omitted and when to read it, plus a generated-file
# header. AGENTS.md stays the single owner of every rule; the rendered copy is
# derived and never edited. Exit 2 means malformed markers (nested, stray, or
# unterminated) and exit 3 means the input marks nothing, so there is nothing
# to omit and the caller should let the harness load AGENTS.md itself.
# When the sibling .agents/skills/ holds secondmate-omitted skills (below), the
# rendered copy also names them and where each stays readable.
#
# `skills` prints, one per line and sorted, the directory name of every skill
# under <home>/.agents/skills/ whose SKILL.md frontmatter carries
#   metadata:
#     secondmate: omit
# That frontmatter line is the single owner of which skills are primary-only;
# a secondmate launch hides those skills from its skills list, while each
# SKILL.md stays on disk. Pi reads the generated file `write` maintains, and
# bin/fm-spawn.sh passes the same names to Codex and Claude as launch flags.
#
# `write` renders <home>/AGENTS.md into <home>/AGENTS.override.md atomically
# and prints the written path. Pi and Codex load AGENTS.override.md instead of
# AGENTS.md in the same directory; bin/fm-spawn.sh points a Claude secondmate at
# it explicitly. A render failure removes a previously generated file so a
# stale copy never shadows the current contract, and exits nonzero. An existing
# AGENTS.override.md this script did not generate is never touched (exit 1).
# A home whose git checkout does not ignore AGENTS.override.md is refused
# (exit 1) so the generated file can never dirty it and block its sync.
# `write` then maintains <home>/.agents/skills/.fdignore, which lists the
# omitted skill directories: Pi's skill discovery honors ignore files inside a
# skill directory, and among agent search tools only fd reads this name, so
# ripgrep still finds the hidden skills. That half never fails the write: a
# foreign .fdignore, or a home whose checkout does not ignore the path, is
# skipped with a warning and Pi lists every skill. With nothing omitted, a
# generated .fdignore is removed.
# `clear` removes both generated files and leaves any other file alone.
# The home must carry the .fm-secondmate-home marker; a primary home is refused.
set -u

MARKER_PREFIX='<!-- fm-secondmate-context: generated'
HEADER="$MARKER_PREFIX from AGENTS.md at secondmate launch by bin/fm-secondmate-context.sh; edits are overwritten -->"
SKILLS_MARKER_PREFIX='# fm-secondmate-context: generated'
SKILLS_HEADER="$SKILLS_MARKER_PREFIX at secondmate launch by bin/fm-secondmate-context.sh from each skill's secondmate: omit metadata; edits are overwritten"

usage() {
  echo "usage: fm-secondmate-context.sh render <agents-md> | skills <home> | write <secondmate-home> | clear <secondmate-home>" >&2
  exit 2
}

# The directory names of the skills under <dir>/.agents/skills whose SKILL.md
# frontmatter metadata marks them secondmate: omit.
omitted_skills() {
  local skill
  for skill in "$1"/.agents/skills/*/SKILL.md; do
    [ -f "$skill" ] || continue
    awk '
      NR == 1 { if ($0 != "---") exit; next }
      $0 == "---" { exit }
      /^metadata:[[:space:]]*$/ { meta = 1; next }
      meta && /^[^[:space:]]/ { meta = 0 }
      meta && /^[[:space:]]+secondmate:[[:space:]]*omit[[:space:]]*$/ { found = 1; exit }
      END { exit !found }
    ' "$skill" && basename "$(dirname "$skill")"
  done | LC_ALL=C sort
}

render() {
  local src=$1
  [ -f "$src" ] || {
    echo "error: $src is not a readable file" >&2
    return 1
  }
  local skills
  skills=$(omitted_skills "$(dirname "$src")" | awk '{ printf "%s`%s`", (NR > 1 ? ", " : ""), $0 }')
  awk -v header="$HEADER" -v skills="$skills" '
    BEGIN { print header; inblock = 0; blocks = 0; noted = 0 }
    /^<!-- secondmate-omit: .* -->$/ {
      if (inblock) { printf "error: nested secondmate-omit marker at line %d\n", NR > "/dev/stderr"; err = 1; exit 2 }
      text = $0
      sub(/^<!-- secondmate-omit: /, "", text)
      sub(/ -->$/, "", text)
      print "> Omitted from secondmate context (read it in this home'"'"'s AGENTS.md when it applies): " text "."
      inblock = 1; blocks++
      next
    }
    /^<!-- \/secondmate-omit -->$/ {
      if (!inblock) { printf "error: stray secondmate-omit end marker at line %d\n", NR > "/dev/stderr"; err = 1; exit 2 }
      inblock = 0
      next
    }
    inblock { next }
    {
      print
      if (!noted && /^# /) {
        print ""
        print "This is this secondmate home'"'"'s always-loaded copy of `AGENTS.md`, regenerated at every secondmate launch with primary-only blocks replaced by one-line pointers."
        print "`AGENTS.md` remains the complete authority: read a pointed-to block there whenever its trigger applies."
        if (skills != "") {
          print "Primary-only skills are hidden from this secondmate'"'"'s skills list: " skills "."
          print "Each stays at `.agents/skills/<name>/SKILL.md`; read it there whenever its trigger applies."
        }
        noted = 1
      }
    }
    END {
      if (err) exit 2
      if (inblock) { print "error: unterminated secondmate-omit block" > "/dev/stderr"; exit 2 }
      if (blocks == 0) { print "error: no secondmate-omit blocks to render" > "/dev/stderr"; exit 3 }
    }
  ' "$src"
}

home_dir() {
  local home=$1
  [ -d "$home" ] && [ -f "$home/.fm-secondmate-home" ] || {
    echo "error: $home is not a seeded secondmate home" >&2
    return 1
  }
  (cd "$home" && pwd -P)
}

is_generated() {
  local first
  IFS= read -r first <"$1" || true
  case "$first" in
  "$MARKER_PREFIX"*) return 0 ;;
  esac
  return 1
}

is_generated_skills() {
  local first
  IFS= read -r first <"$1" || true
  case "$first" in
  "$SKILLS_MARKER_PREFIX"*) return 0 ;;
  esac
  return 1
}

# Remove a generated file; 0 when nothing generated remains, 1 when a foreign
# file occupies the path. The second argument is the generated-file test.
clear_generated() {
  local out=$1 test=$2
  [ -e "$out" ] || [ -L "$out" ] || return 0
  if [ -f "$out" ] && [ ! -L "$out" ] && "$test" "$out"; then
    rm -f "$out"
    return 0
  fi
  echo "error: $out was not generated by fm-secondmate-context.sh; leaving it untouched" >&2
  return 1
}

clear_override() { clear_generated "$1" is_generated; }
clear_skills() { clear_generated "$1" is_generated_skills; }

# Maintain <home>/.agents/skills/.fdignore; always returns 0 because the
# trimmed contract is already in place and a skipped skills trim only leaves
# Pi listing every skill.
write_skills() {
  local home=$1 dir=$1/.agents/skills out names tmp
  out=$dir/.fdignore
  [ -d "$dir" ] || return 0
  names=$(omitted_skills "$home")
  if [ -z "$names" ]; then
    clear_skills "$out" || true
    return 0
  fi
  if [ -e "$out" ] || [ -L "$out" ]; then
    if [ ! -f "$out" ] || [ -L "$out" ] || ! is_generated_skills "$out"; then
      echo "warning: $out was not generated by fm-secondmate-context.sh; leaving it untouched, so Pi lists every skill" >&2
      return 0
    fi
  fi
  if git -C "$home" rev-parse --git-dir >/dev/null 2>&1 &&
    ! git -C "$home" check-ignore -q .agents/skills/.fdignore; then
    clear_skills "$out" || true
    echo "warning: $home does not ignore .agents/skills/.fdignore; Pi lists every skill until the home syncs" >&2
    return 0
  fi
  tmp="$dir/.fdignore.tmp.$$"
  if ! { printf '%s\n' "$SKILLS_HEADER"; printf '%s\n' "$names" | sed 's|.*|/&/|'; } >"$tmp" ||
    ! mv -f "$tmp" "$out"; then
    rm -f "$tmp"
    echo "warning: could not write $out; Pi lists every skill" >&2
  fi
  return 0
}

[ "$#" -eq 2 ] || usage
case "$1" in
render)
  render "$2"
  ;;
skills)
  [ -d "$2" ] || {
    echo "error: $2 is not a directory" >&2
    exit 1
  }
  omitted_skills "$2"
  ;;
write)
  home=$(home_dir "$2") || exit 1
  out="$home/AGENTS.override.md"
  if [ -e "$out" ] || [ -L "$out" ]; then
    if [ ! -f "$out" ] || [ -L "$out" ] || ! is_generated "$out"; then
      echo "error: $out was not generated by fm-secondmate-context.sh; leaving it untouched" >&2
      exit 1
    fi
  fi
  # An unignored file would leave the home checkout dirty and block its next
  # fast-forward, so a home whose tracked .gitignore predates this file keeps
  # loading AGENTS.md until it syncs.
  if git -C "$home" rev-parse --git-dir >/dev/null 2>&1 &&
    ! git -C "$home" check-ignore -q AGENTS.override.md; then
    echo "error: $home does not ignore AGENTS.override.md; leaving the full AGENTS.md in place" >&2
    exit 1
  fi
  tmpdir="$home/state"
  [ -d "$tmpdir" ] || tmpdir=$home
  tmp="$tmpdir/.AGENTS.override.md.tmp.$$"
  status=0
  render "$home/AGENTS.md" >"$tmp" || status=$?
  if [ "$status" -ne 0 ]; then
    rm -f "$tmp"
    clear_override "$out" || true
    clear_skills "$home/.agents/skills/.fdignore" || true
    exit "$status"
  fi
  mv -f "$tmp" "$out" || {
    rm -f "$tmp"
    echo "error: could not write $out" >&2
    exit 1
  }
  write_skills "$home"
  printf '%s\n' "$out"
  ;;
clear)
  home=$(home_dir "$2") || exit 1
  status=0
  clear_override "$home/AGENTS.override.md" || status=1
  clear_skills "$home/.agents/skills/.fdignore" || status=1
  exit "$status"
  ;;
*)
  usage
  ;;
esac
