#!/usr/bin/env bash
set -euo pipefail

# WorktreeRemove hook for jj workspaces.
# Input: JSON on stdin with { worktree_path, cwd, ... }
# Output: ignored (exit 0 on success).

exec "$(dirname "$0")/workspace-lifecycle.sh" remove-hook
