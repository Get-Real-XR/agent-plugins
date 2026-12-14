# Jujutsu reference

Use this guide in an existing jj repository. Examples use Nushell and
jj 0.47.1. Check `jj --version` and `jj help COMMAND` on other versions.
Replace uppercase placeholders with the names or IDs from your repository.

## Locate the work

A change ID follows a logical change through rewrites. A commit ID names
one exact version. A bookmark names a commit and normally follows a rewrite
of that commit. Creating a child leaves the bookmark where it was.

`@` names the current workspace's working-copy commit. Most commands first
record edits to tracked files and new files eligible for tracking. For
a prompt or a passive query, add `--ignore-working-copy`. The result can
lag behind edits on disk.

| Question | Command |
|---|---|
| Where am I? | `jj status` and `jj workspace list` |
| Which changes lead here? | `jj log --revisions 'trunk()..@'` |
| What does one change do? | `jj show REV` |
| What differs between two trees? | `jj diff --from BASE --to TIP` |
| How has this change evolved? | `jj evolog --revisions REV` |
| What did an operation change? | `jj op log`, then `jj op show OP` |
| Who last changed these lines? | `jj file annotate PATH` |
| Where did this text occur? | `jj file search --revision REV --skip-binary --pattern TEXT` |

## Work with changes

Before editing earlier work, inspect `jj log --revisions 'REV:: & working_copies()'`.
Rewriting an ancestor normally rebases its descendants, which can affect
other workspaces. A rebase can record a conflict for later resolution.

| Intent | Command |
|---|---|
| Describe the current change in place | `jj describe --message 'MESSAGE'` |
| Start a new change on one or more parents | `jj new REV` or `jj new LEFT RIGHT` |
| Edit an existing change | `jj edit REV` |
| Edit one file in an earlier revision | `jj file edit --revision REV PATH` |
| Delete a file there and propagate the deletion | `jj file delete --revision REV PATH` |
| Copy a file into the working copy | `jj restore --from REV PATH` |
| Split interactively or by fileset | `jj split` or `jj split --message 'MESSAGE' 'glob:"**/*.rs"'` |
| Fold the working copy into its parent | `jj squash --into '@-'` |
| Distribute edits to ancestors by line history | `jj absorb` |
| Copy a change with a new identity | `jj duplicate REV` |
| Move one revision | `jj rebase --revision REV --onto DEST` |
| Move a revision with its descendants | `jj rebase --source REV --onto DEST` |
| Move the whole branch relative to a destination | `jj rebase --branch REV --onto DEST` |
| Rearrange changes interactively | `jj arrange` |
| Run a check across revisions without amending them | `jj run --ignore-changes --revisions 'BASE..TIP' -- COMMAND` |
| Find a regression | `jj bisect run --range 'GOOD..BAD' -- COMMAND` |

`jj run` normally amends each revision with the command's edits.
`--ignore-changes` prevents those amendments. The command can still have
external effects. Bisection changes the working copy, so record the
starting commit ID first.

## Preview the first push

Suppose the working copy contains the finished edit and `origin` is the
intended remote. This example previews a new bookmark called `feature`.

```nushell
jj commit --message 'feat: add a note'
jj bookmark set feature --revision '@-'
jj git push --remote origin --bookmark feature --dry-run
```

Here `jj commit` creates a new empty working copy. Its parent `@-` contains
the edit. If you used `jj describe` instead, the edit would still be at
`@`. Check the target with `jj show feature` before publishing. A push
includes the target and its missing ancestors. Later descendants stay
local. Follow the project's approval rules before omitting `--dry-run`.

- Fetch with `jj git fetch --remote origin`. A plain fetch uses configured
  remotes, falling back to the only remote or to `origin` with several.
- Use `jj bookmark list --all-remotes` to inspect the last known remote
  positions. Track a remote bookmark with `jj bookmark track NAME@origin`.
  Use `jj bookmark untrack NAME@origin` to stop tracking it.
- Use `jj bookmark set NAME --revision REV` to create or move a bookmark.
  Use `jj bookmark advance NAME --to REV` to advance an existing one.
- `jj bookmark forget NAME` drops the local bookmark without requesting
  remote deletion. `jj bookmark delete NAME` marks a tracked bookmark for
  deletion on a push that includes it. Preview the exact target.
- Push selection depends on `git.push` and `revsets.git-push`. A push can
  target multiple remotes. Name one remote and bookmark for a narrow push.
  Check the result on each remote separately.
- In a colocated workspace, jj synchronizes Git refs automatically. Some
  operations still reset Git's staging area. In a non-colocated workspace,
  use `jj git export` to update Git's remote-tracking refs after a fetch or push.

## Read the graph

Quote expressions containing shell metacharacters. A revset selects commits.
A fileset selects paths, such as `jj diff '~glob:"**/*.lock"'`.

| Expression | Meaning |
|---|---|
| `@-`, `@+` | Parents and children of the working copy |
| `::X`, `X::` | Ancestors and descendants, including X |
| `X::Y` | Commits on paths from X to Y, inclusive |
| `X..Y` | Ancestors of Y excluding ancestors of X |
| `X & Y`, `X ~ Y`, `~X` | Intersection, difference, complement |
| `X \| Y` | Union |

### Functions

| Example | Selects |
|---|---|
| `trunk()` | Configured mainline |
| `bookmarks()` | Local bookmark targets |
| `remote_bookmarks(remote="origin")` | Remote bookmark targets at origin |
| `heads(::@)` | Members with no other descendant in the set |
| `roots(@::)` | Members with no other ancestor in the set |
| `ancestors(@, 2)` | Working copy and its parents |
| `descendants(@)` | Working copy and all descendants |
| `parents(@)` | Direct parents |
| `children(@)` | Direct children |
| `fork_point(@ \| trunk())` | Common ancestors nearest both tips |
| `description("fix:*")` | Descriptions matching a whole-value glob |
| `author(substring:"example")` | Authors containing the given text |
| `mine()` | Changes matching the configured author email |
| `empty()` | Commits with an empty diff |
| `conflicts()` | Commits with file conflicts |
| `divergent()` | Multiple visible versions of a change |
| `immutable()` | Protected commits |
| `working_copies()` | All workspace targets |
| `mutable()` | Commits open to edits |
| `present(feature)` | The named revision if it exists |
| `latest(@::, 1)` | Most recent committer timestamp in the set |
| `files("notes")` | Commits changing the named path |

## Workspaces and recovery

Workspaces have separate files and share history, bookmarks and the
operation log. `jj workspace add --name NAME --revision BASE PATH` starts
a new change on BASE. Without a revision it uses the current change's
parents. Use `--colocate` when the added workspace also needs a Git worktree.

- Identify the active workspace even when several point to the same commit
  with `jj workspace list --template 'if(current_workspace, name)'`.
  Templates can also query history, for example
  `jj log --no-graph --revisions @ --template 'revset("conflicts()").len()'`.
- If your workspace is stale, inspect it before `jj workspace update-stale`.
  Check `jj status` and `jj log --revisions 'divergent() | conflicts()'` afterward.
- For divergent versions, compare them before using
  `jj converge --revisions 'change_id(ID)'`. Check the result for file
  conflicts. Use `jj resolve --tool :editor` to edit conflict markers.
- To reverse a particular operation, inspect `jj op show OP` before
  `jj op revert OP`. Check later work and other workspaces. Since 0.46,
  `jj undo` normally refuses another workspace's operation. Agents can
  still share a workspace. Neither operation retracts a remote push.
- `jj revert --revision REV --onto @` creates a new inverse change.
  `jj abandon REV` removes a change from visible history and normally
  rebases descendants onto its parents.
- Before retiring your own workspace, check for active users, ignored
  files and outstanding edits. Run `jj status` there and verify that the
  repository retains the work. From another workspace, use
  `jj --ignore-working-copy workspace forget NAME`. Move the directory to
  recoverable trash only after verifying its path and contents.

To check this guide from the marketplace root, run
`uv run --script shared/check_examples.py`. The checks use local repositories
and preview pushes without publishing.

See the [versioned reference](https://docs.jj-vcs.dev/v0.47.1/cli-reference/)
or run `jj help --keyword revsets` for query syntax.
