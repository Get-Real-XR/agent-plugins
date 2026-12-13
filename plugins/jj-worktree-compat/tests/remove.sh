#!/usr/bin/env bash
# Check idle retirement and preservation of edits and ambiguous paths.
# Needs jj 0.46 or later, which colocates added workspaces.
#
# Usage: tests/remove.sh
set -euo pipefail

hooks="$(cd "$(dirname "$0")/.." && pwd)/hooks"
t=$(mktemp -d)
t=$(cd "$t" && pwd -P)
trap 'rm -rf "$t"' EXIT
export HOME="$t/home" XDG_STATE_HOME="$t/state" XDG_DATA_HOME="$t/data"
mkdir -p "$HOME"
export JJ_CONFIG="$t/config.toml" JJ_WORKTREE_COMPAT_DIR="$t/workspaces"
printf 'user.name = "probe"\nuser.email = "probe@example.com"\n' >"$JJ_CONFIG"
fail() { echo "FAIL: $*"; exit 1; }

# Stands in for jj before 0.46 by refusing `jj workspace remove`.
mkdir -p "$t/old-jj"
cat >"$t/old-jj/jj" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = workspace ] && [ "\${2:-}" = remove ]; then
  echo "error: unrecognized subcommand 'remove'" >&2
  exit 2
fi
exec "$(command -v jj)" "\$@"
EOF
chmod +x "$t/old-jj/jj"

repo="$t/repo"
jj git init "$repo" >/dev/null 2>&1
(cd "$repo" && echo base >base.txt && jj commit -m base >/dev/null 2>&1)

check() { # name, caller (repo|workspace), directory (kept|gone), jj (new|old)
  local name=$1 caller=$2 directory=$3 version=$4 dest cwd path=$PATH
  dest=$(jq -nc --arg name "$name" --arg cwd "$repo" '{session_id:"creator", name: $name, cwd: $cwd}' |
    "$hooks/jj-worktree-create.sh")
  [ -f "$dest/.git" ] || fail "$name: the new workspace has no Git worktree"
  if [ "$directory" = edited ]; then echo edit >"$dest/edit"; fi
  [ "$directory" = gone ] && rm -rf "$dest"
  if [ "$caller" = workspace ]; then cwd=$dest; else cwd=$repo; fi
  [ "$version" = old ] && path="$t/old-jj:$PATH"

  jq -nc --arg path "$dest" --arg cwd "$cwd" '{session_id:"creator", worktree_path: $path, cwd: $cwd}' |
    (cd "$t" && PATH=$path "$hooks/jj-worktree-remove.sh")

  if [ "$directory" = edited ]; then
    [ -f "$dest/edit" ] || fail "lost edited workspace"
    echo "ok: $name"
    return
  fi
  [ ! -e "$dest" ] || fail "$name: the directory is still there"
  if [ "$directory" = gone ]; then
    # Without a directory, no owner marker remains to verify.
    (cd "$repo" && jj workspace list -T 'name ++ "\n"') | grep -qxF "$name" ||
      fail "removed a registration without ownership evidence"
    echo "ok: $name"
    return
  fi
  if (cd "$repo" && jj workspace list -T 'name ++ "\n"') | grep -qxF "$name"; then
    fail "$name: jj still lists the workspace"
  fi
  if git -C "$repo" worktree list --porcelain | grep -qxF "worktree $dest"; then
    fail "$name: Git still lists the worktree"
  fi
  echo "ok: $name"
}

check from-repo repo kept new
check preserve repo edited new
check from-workspace workspace kept new
check directory-gone repo gone new
check old-jj repo kept old

# A late SessionEnd must leave a new owner's workspace alone.
replacement=$(jq -nc --arg cwd "$repo" '{session_id:"other", name:"from-repo", cwd:$cwd}' |
  "$hooks/jj-worktree-create.sh")
if jq -nc --arg cwd "$repo" '{session_id:"creator", name:"from-repo", cwd:$cwd}' |
  "$hooks/jj-worktree-create.sh" 2>/dev/null; then fail "returned another session's workspace"; fi
"$hooks/workspace-lifecycle.sh" cleanup-session creator
[ -d "$replacement" ] || fail "stale session retired another session's workspace"

# Force the move to fail after forget, then retry creation.
input=$(jq -nc --arg cwd "$repo" '{session_id:"failed", name:"failed", cwd:$cwd}')
dest=$("$hooks/jj-worktree-create.sh" <<<"$input")
mkdir "$t/broken"
for tool in gio trash trash-put; do ln -s "$(type -P false)" "$t/broken/$tool"; done
jq -nc --arg path "$dest" '{session_id:"failed", worktree_path:$path}' |
  PATH="$t/broken:$PATH" "$hooks/jj-worktree-remove.sh"
[ -d "$dest" ] || fail "failed trash lost the folder"
if (cd "$repo" && jj workspace list -T 'name ++ "\n"') | grep -qxF failed; then
  fail "test never reached the trash operation"
fi
echo retained >"$dest/untracked"
if "$hooks/jj-worktree-create.sh" <<<"$input" 2>/dev/null; then fail "accepted a collision"; fi
[ -f "$dest/untracked" ] || fail "retry lost retained files"
echo "ok: path reuse and failed trash"

manual="$t/workspaces/repo/manual"
(cd "$repo" && jj workspace add --name manual "$manual" >/dev/null 2>&1)
if jq -nc --arg cwd "$repo" '{session_id:"creator", name:"manual", cwd:$cwd}' |
  "$hooks/jj-worktree-create.sh" 2>/dev/null; then fail "claimed an unmarked workspace"; fi
[ ! -e "$manual/.jj/compat-session" ] || fail "assigned ownership to a manual workspace"
echo "ok: unmarked workspace stays unclaimed"
