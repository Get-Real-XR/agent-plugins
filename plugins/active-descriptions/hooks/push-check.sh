#!/bin/bash

# PreToolUse(Bash) hook: refuse a `jj git push` that would publish a change
# whose description is out of date. jj itself refuses changes with no
# description; this adds the ones whose diff moved on since they were
# described. A push is where a description starts to matter to others, and
# unlike the end of a turn, the work is done by then.
#
# The command is split at `&&`, `||`, `;`, `|` and newlines, following `cd`.
# Check each destination separately. A change on one remote can still be
# new to another. This hook is advisory when it cannot parse a command.

source "$(dirname "$0")/plugin-bin.sh"

input=$(cat)
case "$input" in *"git push"*) ;; *) exit 0 ;; esac
command=$(jq -r '.tool_input.command // ""' <<<"$input")
dir=$(jq -r '.cwd // ""' <<<"$input")
[ -n "$dir" ] || dir=$PWD

resolve() { # path relative to $dir
  case "$1" in
    /*) printf '%s' "$1" ;;
    \~ | \~/*) printf '%s' "$HOME${1#\~}" ;;
    *) printf '%s' "$dir/$1" ;;
  esac
}
ref_revset() {
  case "$2" in
    *:*) printf '%s(%s)' "$1" "${2%%:*}:\"${2#*:}\"" ;;
    *) printf '%s("%s")' "$1" "$2" ;;
  esac
}

# Resolve plain names and glob patterns against the configured remotes.
# Keep URLs out of the hook's output. A plain push uses git.push, the sole
# remote, or origin when there are several.
destinations() {
  local configured pattern name
  local -a names=()
  while read -r name _; do
    [ -z "$name" ] || names+=("$name")
  done < <(jj --ignore-working-copy git remote list 2>/dev/null)
  if [ "$#" -eq 0 ]; then
    configured=$(jj --ignore-working-copy config list --template 'json(value)' git.push 2>/dev/null)
    if [ -n "$configured" ]; then
      while IFS= read -r pattern; do set -- "$@" "$pattern"; done \
        < <(jq -r 'if type == "array" then .[] else . end' <<<"$configured")
    elif [ "${#names[@]}" -eq 1 ]; then
      set -- "${names[0]}"
    else
      set -- origin
    fi
  fi
  for name in "${names[@]}"; do
    for pattern in "$@"; do
      case "$pattern" in
        exact:*) [ "$name" = "${pattern#exact:}" ] || continue ;;
        substring:*) [[ "$name" == *"${pattern#substring:}"* ]] || continue ;;
        *)
          # An unprefixed remote selector is also a glob.
          # shellcheck disable=SC2053
          [[ "$name" == ${pattern#glob:} ]] || continue ;;
      esac
      printf '%s\n' "$name"
      break
    done
  done
}

# Only the local targets of refs tracked at this destination are eligible
# for --tracked, --revision and the default selection. A remote target
# alone points at the old commit, before the pending push.
tracked_targets() {
  local kind
  for kind in bookmark tag; do
    jj --ignore-working-copy "$kind" list --tracked --remote "exact:$1" \
      --template 'if(!remote && normal_target && !synced, normal_target.commit_id() ++ "|")' \
      2>/dev/null || return 1
  done
}

bin=""
reason=""
nl=$'\n'
while IFS= read -r segment; do
  set -f
  read -ra words <<<"$segment"
  set +f
  [ ${#words[@]} -gt 0 ] || continue
  for i in "${!words[@]}"; do
    words[i]=${words[i]//\"/}
    words[i]=${words[i]//\'/}
  done
  if [ "${words[0]}" = cd ]; then
    dir=$(resolve "${words[1]:-$HOME}")
    continue
  fi
  [ "${words[0]}" = jj ] || continue

  repo=$dir
  i=1
  while [ "$i" -lt ${#words[@]} ]; do
    case "${words[i]}" in
      -R | --repository) repo=$(resolve "${words[i + 1]:-}"); i=$((i + 2)) ;;
      --repository=*) repo=$(resolve "${words[i]#*=}"); i=$((i + 1)) ;;
      --config | --config-file | --at-op | --at-operation | --color) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *) break ;;
    esac
  done
  [ "${words[i]:-}" = git ] && [ "${words[i + 1]:-}" = push ] || continue
  i=$((i + 2))

  remotes=()
  heads=()
  revisions=()
  tracked=false
  explicit=false
  dry_run=false
  while [ "$i" -lt ${#words[@]} ]; do
    word=${words[i]}
    value=${words[i + 1]:-}
    case "$word" in
      -b | --bookmark) heads+=("$(ref_revset bookmarks "$value")"); explicit=true; i=$((i + 2)) ;;
      --bookmark=*) heads+=("$(ref_revset bookmarks "${word#*=}")"); explicit=true; i=$((i + 1)) ;;
      -r | --revision | --revisions) revisions+=("($value)"); explicit=true; i=$((i + 2)) ;;
      --revision=* | --revisions=*) revisions+=("(${word#*=})"); explicit=true; i=$((i + 1)) ;;
      -c | --change) heads+=("($value)"); explicit=true; i=$((i + 2)) ;;
      --change=*) heads+=("(${word#*=})"); explicit=true; i=$((i + 1)) ;;
      --named) heads+=("(${value#*=})"); explicit=true; i=$((i + 2)) ;;
      --named=*) heads+=("(${word#*=*=})"); explicit=true; i=$((i + 1)) ;;
      -t | --tag) heads+=("$(ref_revset tags "$value")"); explicit=true; i=$((i + 2)) ;;
      --tag=*) heads+=("$(ref_revset tags "${word#*=}")"); explicit=true; i=$((i + 1)) ;;
      --tracked) tracked=true; explicit=true; i=$((i + 1)) ;;
      --all) heads+=("bookmarks() | tags()"); explicit=true; i=$((i + 1)) ;;
      --deleted) explicit=true; i=$((i + 1)) ;;
      --dry-run) dry_run=true; i=$((i + 1)) ;;
      --remote) remotes+=("$value"); i=$((i + 2)) ;;
      --remote=*) remotes+=("${word#*=}"); i=$((i + 1)) ;;
      *) i=$((i + 1)) ;;
    esac
  done
  $dry_run && continue
  if ! $explicit; then
    # Let jj bind the remote parameter in the configured selection.
    selection=$(cd "$repo" && jj --ignore-working-copy config list \
      --include-defaults --template value revsets.git-push 2>/dev/null) || continue
  fi

  ranges=()
  while IFS= read -r remote; do
    targets=("${heads[@]}")
    if ! $explicit || $tracked || [ "${#revisions[@]}" -gt 0 ]; then
      refs=$(cd "$repo" && tracked_targets "$remote") || continue
      if [ -n "$refs" ]; then
        eligible="(${refs%|})"
        if ! $explicit; then
          selected=$(cd "$repo" && jj --ignore-working-copy \
            --config "revset-aliases.\"push_targets(remote)\"=$selection" \
            log --no-graph --revisions "$eligible & push_targets(\"$remote\")" \
            --template 'commit_id ++ "|"' 2>/dev/null) || continue
          [ -z "$selected" ] || targets+=("${selected%|}")
        elif $tracked; then
          targets+=("$eligible")
        else
          targets+=("$eligible & ($(IFS='|'; printf '%s' "${revisions[*]}"))")
        fi
      fi
    fi
    [ "${#targets[@]}" -gt 0 ] || continue
    known="remote_bookmarks(remote=exact:\"$remote\") | remote_tags(remote=exact:\"$remote\")"
    ranges+=("(::($(IFS='|'; printf '%s' "${targets[*]}")) ~ ::($known))")
  done < <(cd "$repo" && destinations "${remotes[@]}")
  [ "${#ranges[@]}" -gt 0 ] || continue
  revset=$(IFS='|'; printf '(%s) ~ empty()' "${ranges[*]}")
  [ -n "$bin" ] || bin=$(plugin_bin jj-stale-descriptions) || exit 0
  found=$(cd "$repo" 2>/dev/null && "$bin" "$revset" 2>/dev/null) || continue
  [ -n "$found" ] && reason="${reason:+$reason$nl}$found"
done < <(awk '{ gsub(/&&|\|\||[;|]/, "\n"); print }' <<<"$command")

[ -n "$reason" ] || exit 0
ack="$(cd "$(dirname "$0")" && pwd)/ack.sh"
jq -nc --arg found "$reason" --arg ack "$ack" '{hookSpecificOutput: {
  hookEventName: "PreToolUse",
  permissionDecision: "deny",
  permissionDecisionReason: (
    "active-descriptions: this push would publish changes whose descriptions are out of date:\n" +
    $found +
    "\nUpdate each description with the describe skill. If one still fits after a formatting-only or generated change, acknowledge it instead, from its workspace: \"" +
    $ack + "\" <change-id>. Then push again.")}}'
