#!/usr/bin/env bash
# fm-captain-calls-lib.sh - read all of a home's calls held for the captain.
#
# A call held for the captain is a backlog row that is not done and has hold kind
# `captain`, whatever its task kind. This library reads every row of one home
# with a single `bin/fm-tasks-axi.sh list`, because one `show` per task is far
# too slow on a long backlog; only the few calls named below are shown as well.
# bin/fm-captain-calls.jq shapes the rows and owns the matching rule. It reads
# only, and needs jq, perl and tasks-axi.
#
# Source this file; it defines functions only.
#
# fm_calls_rows_json <home> [<task-id>...]
#   Print one JSON array of <home>'s backlog rows, held or not:
#     {id, state, kind, repo, title, captain, held, hold_kind, until, created,
#      blocked_by[], priority, reason, hold_set, origin, reports[], body, cut,
#      title_cut}
#   A row named by a <task-id> has its title and body read in full.
#   kind      `task` for a row that names none, as tasks-axi lists it
#   captain   a call held for the captain, also after its `until` date
#   held      tasks-axi reports the hold in force today
#   hold_kind also set on a hold whose date has come
#   until, created   YYYY-MM-DD
#   blocked_by       the blockers that are not done
#   reason    the decoded hold reason
#   hold_set  the `Captain hold set:` stamp on the body's first line
#   origin    the first `Captain hold origin:` line, else the first `Origin:` line
#   reports   the data/<id>/report.md paths named in reason and body
#   cut       the listing shortened the title or the body; its notice is removed,
#             so read `show <id> --full` when the whole text matters. With `cut`,
#             a null origin or a short reports list can mean it lies further down.
#             A call that was answered and then held again has that answer above
#             its origin, so when the listing cut it, it is read in full.
#   title_cut the title is one of the shortened fields
#   An empty value is null, and an empty list is [].
#   <home> is read as its own FM_HOME; the caller's state, data and config
#   overrides apply only when <home> is the caller's own home.
#   A backlog that cannot be read returns nonzero and prints nothing on stdout,
#   so a caller never takes "cannot tell" for "no calls". A data directory with
#   no backlog.md lists as empty, as tasks-axi reads it.
#
# fm_calls_full_row <home> <task-id>
#   Print {title, body} of one row of <home>, both in full. A row that cannot be
#   read returns nonzero and prints nothing on stdout.
#
# fm_calls_related <rows-json> <task-id> <task-text>
#   Print [{id, reason}], in row order: the calls in <rows-json> that may belong
#   to that task. These are hints for a reader, never proof. Start with the task,
#   add the ids its text names (a whole word, or data/<id>/) and the longest
#   other row id that its id extends with `-`, then do the same once more for the
#   ids just added. A call matches when it is in that set, its origin is in it,
#   or its own text names the task. The task itself is listed when it is a call.
#   Only the rows' text is read, so a `cut` row can hide a match.
#   Anything but one array of rows, such as the empty output of a failed read,
#   returns nonzero and prints nothing on stdout.

# bin/fm-tasks-axi.sh for <real>, keeping the caller's overrides only for <own>.
# A failed read sends what it printed to stderr.
fm_calls_tasks_axi() {  # <bin-dir> <real> <own> <tasks-axi args...>
  local dir=$1 real=$2 own=$3 out
  shift 3
  if [ "$real" = "$own" ]; then
    out=$(FM_HOME="$real" "$dir/fm-tasks-axi.sh" "$@" </dev/null) \
      || { printf '%s\n' "$out" >&2; return 1; }
  else
    out=$(env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$real" \
      "$dir/fm-tasks-axi.sh" "$@" </dev/null) \
      || { printf '%s\n' "$out" >&2; return 1; }
  fi
  printf '%s\n' "$out"
}

fm_calls_full_row() {  # <home> <task-id>
  local home=${1-} dir real own full
  dir=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 1
  if [ -z "$home" ] || ! real=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P); then
    printf 'fm-captain-calls: no such home: %s\n' "$home" >&2
    return 1
  fi
  own=$(CDPATH='' cd -- "${FM_HOME:-${FM_ROOT_OVERRIDE:-$dir/..}}" 2>/dev/null && pwd -P) || own=
  full=$(fm_calls_tasks_axi "$dir" "$real" "$own" show "${2-}" --full) || return 1
  printf '%s\n' "$full" | perl -MJSON::PP -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my $json = JSON::PP->new->allow_nonref;
    my %row;
    while (my $line = <STDIN>) {
      chomp $line;
      next unless $line =~ s/^  (title|body): //;
      my $name = $1;
      $row{$name} //= $line =~ /^"/ ? $json->decode($line) : $line;
    }
    die "fm-captain-calls: unreadable task\n" unless defined $row{title} && defined $row{body};
    print $json->canonical->encode(\%row);
  '
}

fm_calls_rows_json() {  # <home>
  local home=${1-} dir real own listing table ids id full
  local fields=hold_kind,hold_until,held,created,blocked_by,priority,hold_reason,body
  dir=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 1
  if [ -z "$home" ] || ! real=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P); then
    printf 'fm-captain-calls: no such home: %s\n' "$home" >&2
    return 1
  fi
  own=$(CDPATH='' cd -- "${FM_HOME:-${FM_ROOT_OVERRIDE:-$dir/..}}" 2>/dev/null && pwd -P) || own=
  listing=$(fm_calls_tasks_axi "$dir" "$real" "$own" list --fields "$fields") || return 1
  # The listing is a `count: N` line and one table: a header naming the columns,
  # then a row per line whose values are bare words or JSON strings. A table that
  # does not add up to the count is refused rather than read in part.
  table=$(printf '%s\n' "$listing" | perl -MJSON::PP -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my $json = JSON::PP->new->allow_nonref;
    my ($count, $want, @names, @rows);
    while (my $line = <STDIN>) {
      chomp $line;
      if (!defined $want) {
        if ($line =~ /^count: (\d+)/) { $count = $1 }
        elsif ($line =~ /^tasks\[(\d+)\]\{([^}]*)\}:$/) { ($want, @names) = ($1, split /,/, $2) }
        next;
      }
      last unless $line =~ s/^  //;
      my @values;
      while ($line =~ /\G("[^"\\]*(?:\\.[^"\\]*)*"|[^,"]*)(,|\z)/gc) {
        push @values, $1;
        last if $2 eq "";
      }
      die "fm-captain-calls: unreadable task row\n" unless @values == @names;
      my %row;
      @row{@names} = map { /^"/ ? $json->decode($_) : $_ } @values;
      push @rows, \%row;
    }
    die "fm-captain-calls: incomplete task list\n"
      unless defined $count && ($want // 0) == $count && @rows == $count;
    print $json->encode(\@rows);
  ') || return 1
  ids=$(printf '%s' "$table" | jq -r --arg mode reread -f "$dir/fm-captain-calls.jq") || return 1
  shift
  for id in ${1+"$@"}; do
    # A row that is gone has nothing to read.
    if printf '%s' "$table" | jq -e --arg id "$id" 'any(.[]; .id == $id)' >/dev/null; then
      ids="$ids"$'\n'"$id"
    fi
  done
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    full=$(fm_calls_full_row "$real" "$id") || return 1
    table=$(printf '%s' "$table" | jq -c --arg id "$id" --slurpfile full <(printf '%s' "$full") \
      'map(if .id == $id then . + $full[0] else . end)') || return 1
  done <<EOF
$ids
EOF
  printf '%s' "$table" | jq -c --arg mode rows -f "$dir/fm-captain-calls.jq"
}

fm_calls_related() {  # <rows-json> <task-id> <task-text>
  local dir
  dir=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 1
  printf '%s' "${1-}" \
    | jq -n -c --arg mode related --arg task "${2-}" --rawfile text <(printf '%s' "${3-}") \
        -f "$dir/fm-captain-calls.jq"
}
