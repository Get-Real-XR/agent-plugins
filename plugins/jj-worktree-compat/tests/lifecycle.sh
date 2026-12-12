#!/usr/bin/env bash
# Checks workspace-lifecycle.sh: which workspaces a session's end removes,
# and what a sweep lists and removes.
#
# Usage: tests/lifecycle.sh
set -euo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/hooks/workspace-lifecycle.sh"
t=$(mktemp -d)
t=$(cd "$t" && pwd -P)
trap 'rm -rf "$t"' EXIT
export HOME="$t/home" XDG_STATE_HOME="$t/state" XDG_DATA_HOME="$t/data" JJ_CONFIG="$t/config.toml"
mkdir -p "$HOME/.claude/projects/p"
printf 'user.name = "probe"\nuser.email = "probe@example.com"\n' >"$JJ_CONFIG"
fail() { echo "FAIL: $*"; exit 1; }

repo="$t/repo"
jj git init "$repo" >/dev/null 2>&1
ws="$HOME/workspaces/repo"
mkdir -p "$ws"

# WorktreeCreate can be the only notification before SessionEnd. A retry
# must return exactly the same path without adding a second record.
create="$(dirname "$script")/jj-worktree-create.sh"
export JJ_WORKTREE_COMPAT_DIR="$HOME/workspaces"
create_input=$(jq -nc --arg cwd "$repo" '{session_id: "hook-session", name: "hook-idle", cwd: $cwd}')
dest=$("$create" <<<"$create_input")
[ "$dest" = "$ws/hook-idle" ] || fail "unexpected hook stdout: $dest"
[ "$("$create" <<<"$create_input")" = "$dest" ] || fail "create retry changed the path"
state="$XDG_STATE_HOME/jj-worktree-compat/sessions/hook-session"
[ -f "$state" ] && [ "$(cat "$state")" = "$dest" ] || fail "expected one hook-created workspace"
busy=$("$create" <<<"${create_input/hook-idle/hook-busy}")
printf 'unsaved\n' >"$busy/edit"
large=$("$create" <<<"${create_input/hook-idle/hook-large}")
dd if=/dev/zero of="$large/unsaved" bs=1048576 count=2 2>/dev/null
"$script" cleanup-session hook-session
[ ! -e "$dest" ] || fail "the idle hook-created workspace leaked"
[ -f "$busy/edit" ] || fail "hook-created edits were lost"
grep -qxF "$busy" "$state" || fail "edited workspace lost its record"
[ -f "$large/unsaved" ] || fail "a rejected snapshot was removed"
grep -qxF "$large" "$state" || fail "rejected snapshot lost its record"
echo "ok: session cleanup covers WorktreeCreate, preserves edits and handles retries"

# An agent adds workspaces; the PostToolUse hook sees each command.
add() { # name, command as the agent wrote it
  (cd "$repo" && jj workspace add --name "$1" "$ws/$1" >/dev/null 2>&1)
  jq -nc --arg c "$2" --arg cwd "$repo" \
    '{session_id: "s1", cwd: $cwd, tool_name: "Bash", tool_input: {command: $c}}' |
    "$script" track
}
add idle 'jj workspace add --name idle $HOME/workspaces/repo/idle'
add busy "cd $repo && jj workspace add --name busy ~/workspaces/repo/busy"
add shared "jj workspace add \"$ws/shared\" -r @-"
add gone "jj workspace add --name gone $ws/gone"
add occupied "jj workspace add --name occupied $ws/occupied"
add visited "jj workspace add --name visited $ws/visited"
(cd "$repo" && jj workspace add --name other "$ws/other" >/dev/null 2>&1)

jq -nc '{session_id: "s1", tool_name: "Bash", tool_input: {command: "ls -la"}}' | "$script" track
[ "$(wc -l <"$XDG_STATE_HOME/jj-worktree-compat/sessions/s1")" -eq 6 ] ||
  fail "expected 6 tracked workspaces, got: $(cat "$XDG_STATE_HOME/jj-worktree-compat/sessions/s1")"

printf 'work\n' >"$ws/busy/notes.txt"
printf '{"cwd":"%s","type":"user"}\n' "$ws/shared" >"$HOME/.claude/projects/p/s2.jsonl"
printf '{"cwd":"%s"}\n{"cwd":"%s"}\n' "$ws/visited" "$repo" >"$HOME/.claude/projects/p/s3.jsonl"
(cd "$repo" && jj workspace forget gone >/dev/null 2>&1)
(cd "$ws/occupied" && exec sleep 60) &
occupant=$!

"$script" cleanup-session s1
[ ! -e "$ws/idle" ] || fail "the idle workspace was kept"
[ -d "$ws/gone" ] || fail "the forgotten folder was removed without explicit permission"
[ ! -e "$ws/visited" ] || fail "a workspace another session only visited earlier was kept"
[ -d "$ws/busy" ] || fail "the workspace with work was removed"
[ -d "$ws/shared" ] || fail "the workspace another session uses was removed"
[ -d "$ws/other" ] || fail "a workspace this session did not add was removed"
[ -d "$ws/occupied" ] || fail "a workspace a process works in was removed"
kill "$occupant"; wait "$occupant" 2>/dev/null || true
(cd "$repo" && jj workspace list -T 'name ++ "\n"') | grep -qx idle && fail "idle is still listed"
grep -qx "$ws/busy" "$XDG_STATE_HOME/jj-worktree-compat/sessions/s1" || fail "busy is no longer tracked"
echo "ok: session end removed idle and visited, kept forgotten, busy, shared, occupied and other"

# A sweep: everything was just used, so nothing is old enough.
out=$("$script" sweep "$repo")
grep -q "^recent .*/other$" <<<"$out" || fail "sweep did not report other as recent: $out"

# Age the workspaces; the shared one is still in use.
for name in busy shared other; do
  find "$ws/$name/.jj/working_copy" -exec touch -t 202601010000 {} +
done
(cd "$repo" && jj workspace add --name left "$t/repo/workspaces/left" >/dev/null 2>&1 || {
  mkdir -p "$t/repo/workspaces" && jj workspace add --name left "$t/repo/workspaces/left" >/dev/null 2>&1; })
(cd "$repo" && jj workspace forget left >/dev/null 2>&1)
out=$("$script" sweep "$repo")
grep -q "^idle .*/other$" <<<"$out" || fail "sweep did not list other as idle: $out"
grep -q "^has work .*/busy$" <<<"$out" || fail "sweep did not keep busy: $out"
grep -q "^in use .*/shared$" <<<"$out" || fail "sweep did not keep shared: $out"
grep -q "^forgotten .*/left " <<<"$out" || fail "sweep did not list the forgotten folder: $out"
"$script" sweep "$repo" --apply >/dev/null
[ ! -e "$ws/other" ] || fail "sweep --apply kept the idle workspace"
[ -d "$t/repo/workspaces/left" ] || fail "sweep --apply removed a forgotten folder without --forgotten"
"$script" sweep "$repo" --apply --forgotten >/dev/null
[ ! -e "$t/repo/workspaces/left" ] || fail "sweep --apply --forgotten kept the forgotten folder"
[ -d "$ws/busy" ] && [ -d "$ws/shared" ] || fail "sweep removed a workspace it should keep"
echo "ok: sweep lists idle, busy, in-use and forgotten workspaces, and removes only what it should"
