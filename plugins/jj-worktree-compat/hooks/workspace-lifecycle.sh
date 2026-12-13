#!/usr/bin/env bash
# Lifecycle of jj workspaces created by hooks or by hand.
#
#   record ID PATH WorktreeCreate: remember the workspace returned to Claude.
#   track          PostToolUse(Bash): remember workspaces this session adds.
#   session-end    SessionEnd: remove this session's idle workspaces.
#   sweep REPO [--apply] [--forgotten]
#                  List a repo's idle workspaces unused for a day, and
#                  folders of workspaces jj has forgotten; remove them with
#                  --apply (forgotten folders also need --forgotten).
#
# A workspace is idle when, after a fresh snapshot, its working-copy change is
# empty and undescribed: everything done there is in commits that outlive the
# workspace. A workspace stays while something else works in it: a Claude or
# Codex session written to in the last hour whose latest cwd is inside it, or
# a process whose current directory is inside it.
set -u

state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/jj-worktree-compat/sessions"

jjq() { jj --no-pager --color never "$@"; }

canonical() { (cd "$1" 2>/dev/null && pwd -P); }

# Whether $1 is the root of an added workspace (whose `.jj/repo` is a file
# pointing at the store) that its repo still lists.
registered() {
  local root
  root=$(canonical "$1") || return 1
  [ -f "$root/.jj/repo" ] || return 1
  jjq -R "$root" --ignore-working-copy workspace list -T 'root ++ "\n"' 2>/dev/null |
    while IFS= read -r listed; do
      [ -n "$listed" ] && [ "$(canonical "$listed")" = "$root" ] && echo yes && break
    done | grep -q yes
}

# Whether the workspace's working-copy change, as jj last recorded it, is
# empty and undescribed.
recorded_idle() {
  [ "$(jjq -R "$1" --ignore-working-copy log --no-graph -r @ \
    -T 'if(empty, if(description, "", "idle"))' 2>/dev/null)" = idle ]
}

# The same after snapshotting the workspace, so recent edits count.
idle() {
  local warnings
  # jj can exit successfully after refusing to snapshot oversized files.
  warnings=$(cd "$1" && jjq status 2>&1 >/dev/null) &&
    [ -z "$warnings" ] && recorded_idle "$1"
}

# Whether a jj command changed the workspace's working copy in the last day.
recent() {
  [ -n "$(find "$1/.jj/working_copy" -mmin -1440 2>/dev/null | head -1)" ]
}

# Whether another session or a process works in $1. $2 is this session's id,
# whose own transcript does not count.
in_use() {
  local root=$1 own=${2:-} transcript cwd
  while IFS= read -r transcript; do
    if [ -n "$own" ]; then
      case "$transcript" in */"$own".jsonl | */"$own"/*) continue ;; esac
    fi
    # The session's latest cwd: one that visited the workspace and moved on
    # no longer holds it.
    cwd=$(tail -c 262144 "$transcript" 2>/dev/null | grep -o '"cwd":"[^"]*"' | tail -1)
    cwd=${cwd#\"cwd\":\"}
    cwd=${cwd%\"}
    case "$cwd" in "$root" | "$root"/*) return 0 ;; esac
  done < <(find "$HOME/.claude/projects" "$HOME/.codex/sessions" -name '*.jsonl' -mmin -60 2>/dev/null)
  if [ -d /proc/self ]; then
    local proc
    for proc in /proc/[0-9]*; do
      case "$(readlink "$proc/cwd" 2>/dev/null)" in "$root" | "$root"/*) return 0 ;; esac
    done
  elif command -v lsof >/dev/null; then
    lsof -a -d cwd -Fn 2>/dev/null | grep -qE "^n$root(/|\$)" && return 0
  fi
  return 1
}

# Only retire a registered workspace. WorktreeRemove may already have run,
# and a directory at the same path may no longer belong to this session.
remove() {
  registered "$1" || return 1
  case "$(uname -s)" in
    Darwin) command -v trash >/dev/null || return 1 ;;
    Linux) command -v gio >/dev/null || command -v trash-put >/dev/null || return 1 ;;
    *) return 1 ;;
  esac
  (cd "$1" && jjq --ignore-working-copy workspace forget >/dev/null 2>&1) || return 1
  trash_folder "$1"
}

trash_folder() {
  case "$(uname -s)" in
    Darwin) trash --stopOnError "$1" ;;
    Linux) gio trash -- "$1" || trash-put "$1" ;;
    *) return 1 ;;
  esac
}

record() {
  local session=$1 root
  case "$session" in "" | . | .. | */*) return 1 ;; esac
  root=$(canonical "$2") || return 1
  [ -f "$root/.jj/repo" ] || return 1
  # Keep ownership inside this workspace so a new directory at the same
  # path cannot inherit an earlier session's cleanup request.
  local owner="$root/.jj/compat-session"
  (set -C; printf '%s\n' "$session" >"$owner") 2>/dev/null ||
    [ "$(cat "$owner" 2>/dev/null)" = "$session" ] || return 1
  mkdir -p "$state_dir" || return 1
  grep -qxF "$root" "$state_dir/$session" 2>/dev/null || printf '%s\n' "$root" >>"$state_dir/$session"
}

owned() {
  [ -n "$2" ] && [ "$(cat "$1/.jj/compat-session" 2>/dev/null)" = "$2" ]
}

retire() {
  owned "$1" "$2" && registered "$1" && ! in_use "$1" "$2" &&
    idle "$1" && owned "$1" "$2" && remove "$1"
}

remove_hook() {
  local input root session
  input=$(cat)
  root=$(jq -er '.worktree_path | select(length > 0)' <<<"$input") || return 1
  session=$(jq -r '.session_id // ""' <<<"$input") || return 1
  [ -d "$root" ] || return 0
  root=$(canonical "$root") || return 1
  retire "$root" "$session" || echo "Keeping workspace for inspection: $root" >&2
}

track() {
  local input session cwd command word path root
  input=$(cat)
  case "$input" in *"workspace add"*) ;; *) return 0 ;; esac
  session=$(jq -r '.session_id // ""' <<<"$input")
  cwd=$(jq -r '.cwd // ""' <<<"$input")
  command=$(jq -r '.tool_input.command // ""' <<<"$input")
  [ -n "$session" ] || return 0
  # Any word of the command that names a workspace root created in the last
  # ten minutes. Never infer ownership from other recent workspaces.
  # Split the command into words without expanding globs in it.
  local found=()
  set -f
  for word in $command; do
    word=${word//\"/}
    word=${word//\'/}
    word=${word%;}
    word=${word/#\$\{HOME\}/$HOME}
    word=${word/#\$HOME/$HOME}
    word=${word/#\~/$HOME}
    case "$word" in "" | -*) continue ;; /*) path=$word ;; *) path=$cwd/$word ;; esac
    [ -f "$path/.jj/repo" ] && [ -n "$(find "$path/.jj/repo" -mmin -10 2>/dev/null)" ] &&
      found+=("$(canonical "$path")")
  done
  set +f
  for root in ${found[@]+"${found[@]}"}; do
    record "$session" "$root"
  done
}

# Claude Code may cancel SessionEnd hooks as it exits, so the cleanup runs
# detached in its own session.
session_end() {
  local session
  session=$(jq -r '.session_id // ""')
  [ -n "$session" ] && [ -f "$state_dir/$session" ] || return 0
  perl -e 'use POSIX; POSIX::setsid(); exec @ARGV' "$0" cleanup-session "$session" \
    </dev/null >/dev/null 2>&1 &
}

cleanup_session() {
  local session=$1 file="$state_dir/$1" root
  case "$session" in "" | . | .. | */*) return 1 ;; esac
  [ -f "$file" ] || return 0
  : >"$file.keep"
  while IFS= read -r root; do
    [ -d "$root" ] || continue
    owned "$root" "$session" || continue
    retire "$root" "$session" || printf '%s\n' "$root" >>"$file.keep"
  done <"$file"
  # Workspaces with work in progress stay tracked, in case the session resumes.
  if [ -s "$file.keep" ]; then mv "$file.keep" "$file"; else rm -f "$file" "$file.keep"; fi
}

sweep() {
  local repo="" apply=false forgotten=false arg
  for arg in "$@"; do
    case "$arg" in --apply) apply=true ;; --forgotten) forgotten=true ;; *) repo=$arg ;; esac
  done
  [ -n "$repo" ] || { echo "usage: $0 sweep REPO [--apply] [--forgotten]" >&2; return 2; }
  local store default_root name root listed=""
  store=$(canonical "$(jjq -R "$repo" --ignore-working-copy root 2>/dev/null)")/.jj/repo || return 1
  [ -f "$store" ] && store=$(cd "$(dirname "$store")" && canonical "$(cat repo)")
  default_root=$(dirname "$(dirname "$store")")

  while IFS=$'\t' read -r name root; do
    [ -n "$root" ] && [ "$name" != default ] || continue
    root=$(canonical "$root") || { echo "missing    $name (listed, but its folder is gone)"; continue; }
    listed="$listed$root"$'\n'
    # Listing judges from jj's last record: a snapshot would itself make
    # the workspace recent. Removing snapshots first and checks again.
    if recent "$root"; then
      echo "recent     $root"
    elif in_use "$root"; then
      echo "in use     $root"
    elif ! $apply; then
      recorded_idle "$root" && echo "idle       $root" || echo "has work   $root"
    elif idle "$root"; then
      remove "$root" && echo "removed    $root" || echo "FAILED     $root"
    else
      echo "has work   $root"
    fi
  done < <(jjq -R "$default_root" --ignore-working-copy workspace list -T 'name ++ "\t" ++ root ++ "\n"' 2>/dev/null)

  local parents=("$default_root/workspaces" "$default_root/.claude/worktrees") parent folder
  case "${JJ_WORKTREE_COMPAT_DIR:-}" in
    /*) parents+=("$JJ_WORKTREE_COMPAT_DIR/$(basename "$default_root")") ;;
    ?*) parents+=("$default_root/$JJ_WORKTREE_COMPAT_DIR") ;;
  esac
  for parent in "${parents[@]}"; do
    for folder in "$parent"/*; do
      [ -f "$folder/.jj/repo" ] || continue
      folder=$(canonical "$folder")
      case "$listed" in *"$folder"$'\n'*) continue ;; esac
      [ "$(cd "$folder/.jj" && canonical "$(cat repo)")" = "$store" ] || continue
      if $apply && $forgotten && ! in_use "$folder"; then
        trash_folder "$folder" && echo "removed    $folder (forgotten)"
      else
        echo "forgotten  $folder ($(du -sh "$folder" 2>/dev/null | cut -f1); edits since it was forgotten are not recorded)"
      fi
    done
  done
}

case "${1:-}" in
  remove-hook) remove_hook ;;
  record) record "$2" "$3" ;;
  track) track ;;
  session-end) session_end ;;
  cleanup-session) cleanup_session "$2" ;;
  sweep) shift; sweep "$@" ;;
  *) echo "usage: $0 track | session-end | sweep REPO [--apply] [--forgotten]" >&2; exit 2 ;;
esac
