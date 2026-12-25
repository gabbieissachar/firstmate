# shellcheck shell=bash
# Scratch homes for the tests of bin/fm-captain-ask.sh. Source after lib.sh, with
# ASK, TMP_ROOT and TASKS_AXI_BIN set.

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

# The scratch home's own environment, with a pinned clock so ids are readable.
env_of() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$@"
}

ask() {  # <home> <args...>   (stdin passes through)
  local home=$1
  shift
  env_of "$home" "$ASK" "$@"
}

hold() {  # <home> <task> [reason]
  local home=$1 task=$2
  env_of "$home" "$ROOT/bin/fm-captain-hold.sh" hold "$task" --title "Gate $task" \
    --reason "${3:-the captain must decide $task}" --repo sample >/dev/null
}

task_state() {  # <home> <task>
  (cd "$1" && tasks-axi show "$2" 2>/dev/null) | sed -n 's/^ *state: *//p' | head -1
}

task_held() {  # <home> <task> -> yes|no
  (cd "$1" && tasks-axi show "$2" 2>/dev/null) | sed -n 's/^ *held: *//p' | head -1
}

record_of() {  # <home> <ask-id>
  printf '%s/state/ask-records/%s.json' "$1" "$2"
}

id_of() {  # <open output>: the id on the ASK_RECORD last line
  printf '%s\n' "$1" | tail -1 | awk '{print $3}'
}

# A piece of work (a row that is not kind captain) held for the captain.
hold_work() {  # <home> <task>
  env_of "$1" "$ROOT/bin/fm-tasks-axi.sh" add "$2" "Work $2" --kind ship --repo sample >/dev/null
  env_of "$1" "$ROOT/bin/fm-captain-hold.sh" hold "$2" --reason "start $2 or not" >/dev/null
}

resolution_of() {  # <home> <task>: the whole row text
  (cd "$1" && tasks-axi show "$2" --full 2>&1)
}

records_in() {  # <home>
  find "$1/state/ask-records" -name 'ask-*.json' 2>/dev/null | wc -l | tr -d ' '
}

# `open` of a card that compares choices, each with a note, so a test of
# behaviour states only what it is about.
compare_open() {  # <home> <open args...>   (card lines on stdin)
  local home=$1
  shift
  printf '{"why":"the test needs it","advice":"Take the first."}\n' > "$home/compare.json"
  ask "$home" open --form compare --card-file "$home/compare.json" "$@"
}

# The same for a card that starts work.
work_open() {  # <home> <open args...>   (card lines on stdin)
  local home=$1
  shift
  printf '{"why":"the test needs it","advice":"Start it.","work":{"builds":"a sample"}}\n' > "$home/work.json"
  ask "$home" open --form work --card-file "$home/work.json" "$@"
}
