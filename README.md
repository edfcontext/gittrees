# GitTrees

A worktree-first Git client for macOS, built with Swift and SwiftUI.

GitTrees treats worktrees as first-class objects. Every worktree of a repository is
shown together with the branch it has checked out, where it lives on disk, and whether
it is dirty — so multiple checkouts of one repository never look like unrelated
repositories.

It is intentionally narrower than SourceTree or GitKraken: open a repository, see its
worktrees and branches, work in one of them, commit, and sync with a remote.

## First-time setup

GitTrees opens a setup guide on first launch. Git is required; Apple Command Line
Tools provide it (`xcode-select --install` in Terminal), or you can select another
Git executable. GitHub CLI is optional and enables pull request features. Install it
from [GitHub CLI](https://github.com/cli/cli#installation), sign in with `gh auth login`,
and choose **Check Again** in the guide. The guide detects common installation paths
and lets you select custom executables. Reopen it at **Help → Setup Guide…**; paths
can also be changed in Settings. Git needs a name and email for commits, which can be
configured for an individual repository in its Info tab.

## Commit suggestions

On supported Macs running macOS 26 or later, commit suggestions use Apple
Intelligence through the Foundation Models framework. Enable Apple Intelligence in
System Settings and allow its on-device model to finish downloading. Build with
the macOS 26 SDK or newer to include this provider.

Suggestions are generated locally from the staged diff. Large diffs are abbreviated,
and generated/lock-file contents are omitted from the evidence. Review the editable
subject before committing. No diff is sent to a cloud service, and no API key is needed.
If Apple Intelligence is unavailable or fails, GitTrees uses a deterministic filename
summary. The footer identifies the provider or explains the fallback. macOS 14 remains
supported, with filename summaries on systems that cannot use Foundation Models.

`swift test` covers provider selection and fallback behavior without requiring Apple
Intelligence. To exercise live on-device suggestions on three synthetic diffs, run
`GITTREES_TEST_APPLE_INTELLIGENCE=1 swift test --filter AppleIntelligenceCommitDrafterTests`.

## Help, acknowledgements and security scanning

Version **1.6.5 (build 18)** includes **Help → GitTrees Help**, **Help → Acknowledgements**,
and the selectable branch history graph.
GitTrees bundles no third-party code, models or Swift package dependencies; the
acknowledgements identify optional external tools used from the local environment.

Select a worktree and choose **Repository → Security Scan…** to run Semgrep CE locally.
Install the optional executable with `brew install semgrep` or `pipx install semgrep`,
then set its path in **Settings → Security Scan**. Semgrep itself is not bundled.

The eight first-party baseline rules cover selected risky Swift, Python,
JavaScript/TypeScript and Java constructs, private-key markers and permissive App
Transport Security settings. Swift analysis in Semgrep CE is experimental. These are
review candidates, not proof of vulnerabilities. This small baseline is not a full
security audit, dependency vulnerability scan or replacement for a maintained rule pack.

Scans use the bundled configuration with metrics and version checks disabled, no
registry download, no login and no autofix. They inspect the current local files,
including uncommitted changes. Semgrep's ignore rules, build/dependency exclusions,
1 MB file limit and per-rule timeouts limit coverage. Findings show file/line locations;
errors, timeouts and empty scans are never reported as a clean result. Cancel or close
the sheet to stop a scan. Run again after changing files.

To validate the integration against an installed Semgrep (tested with 1.178.0), run
`GITTREES_TEST_SEMGREP_PATH=/absolute/path/to/semgrep swift test --filter SecurityScannerTests`.

CI runs the same checked-in rules as a blocking Semgrep 1.178.0 scan. Findings and
scan/configuration failures fail the job; partial-parse warnings remain non-fatal
because Semgrep's Swift support is experimental. Run it locally with
`Scripts/run-semgrep.sh` (or set `SEMGREP_PATH` to an executable). The security workflow
also validates the shipped dependency inventory on every run and reviews pull request
dependency changes against the license and vulnerability rules in
[`OSS_POLICY.md`](OSS_POLICY.md). Neither scan runs as part of `Scripts/build-app.sh`;
they are independent CI gates so a local distributable build does not install tools or
contact external services.

## Git is the source of truth

Errors show a readable explanation, suggested recovery steps and complete technical
details in a bounded, scrollable alert. **OK** and **Copy Details** remain visible even
for very long command output; copying leaves the alert open. Common failures such as
conflicts, authentication, unavailable Git LFS, rejected pushes and file locks have
specific guidance. Unrecognized failures retain the original diagnostics and suggest
reviewing the worktree's current state before retrying. Guidance never runs a repair
automatically. Errors can appear above a form without losing its inputs.

There is no Git implementation here, and no libgit2 or JGit. Every operation runs the
installed `git` binary through Foundation's `Process`, with arguments passed as an array:

```
SwiftUI views
  → observable view models (RepositoryService, PreferencesService)
    → GitClient            builds argument vectors
      → GitProcessRunner   Foundation Process
        → /usr/bin/git
```

No shell is ever involved — no `sh -c`, no command strings — so paths, branch names and
lock reasons containing spaces, quotes or glob characters need no escaping and cannot be
reinterpreted as syntax.

Machine-readable output is used wherever Git offers it:

| Purpose  | Command |
| -------- | ------- |
| Worktrees | `git worktree list --porcelain -z` |
| Status    | `git status --porcelain=v2 -z --branch --untracked-files=all` |
| Branches  | `git for-each-ref --format=…%00…` (`%00` is `for-each-ref`'s literal NUL) |
| History   | `git log -z --format=…%x00…` |
| Commit    | `git log -1 -z --format=…` and `git diff-tree --name-status -z` |

Hooks and Git configuration are left alone: commits run without `--no-verify`, and the
process inherits the user's environment. GitTrees appends the selected executable's
directory and standard Homebrew, MacPorts and system tool directories to PATH, keeping
existing entries first. When those paths contain no Node.js, GitTrees also checks nvm
for its default Node.js and npm. This lets Git find installed LFS filters, credential
helpers and hook tools when GitTrees is launched from Finder. Command-specific
environment overrides still take precedence. Git LFS must be installed separately.

## Features

- **Repositories** — open any directory inside a repository with a native panel
  (⌘O); a linked worktree resolves to the repository it belongs to. **New Repository**
  (⌥⌘N) creates a folder, runs `git init`, and adds a remote in one step. Choosing a folder
  that is not yet a repository offers to `git init` it in place, leaving anything
  already there untouched. Recents are remembered and every open repository window is
  restored at launch. Each window holds one repository: **New Window** (⇧⌘N) opens another,
  and opening a repository while one is already open creates a new window rather than
  replacing it.
- **Worktrees** — path, branch, HEAD, detached, locked and prunable state. Create from
  an existing branch or with a new branch (`git worktree add -b`), lock/unlock, prune
  stale metadata, and remove. The main worktree's branch can be switched with
  `git switch` — from its header, its context menu, or Repository → Switch Main
  Worktree Branch. A branch already checked out in another worktree is offered but
  disabled; Git would refuse it. Missing or prunable checkouts show their condition in
  the detail pane without repeated error alerts, including when the folder remains
  but its `.git` entry is gone. Restore the checkout and refresh, or explicitly prune
  the stale record; pruning keeps any remaining files on disk.
- **Branches** — local and (optionally) remote branches, upstream tracking with
  ahead/behind counts. A filled indicator means the branch has a live worktree; clicking
  it selects that worktree instead of attempting a checkout Git would refuse. A branch
  with no worktree offers *Create Worktree*, *Checkout in Main Worktree*, and
  *Delete Branch…* in its right-click menu. Deletion checks for unmerged work unless
  you explicitly choose *Delete even if not fully merged*. Branches checked out in
  any worktree are protected, and remote branches are kept. Checking out a remote
  branch creates a local tracking branch under an available name.
- **History** — a flat commit list for the selected worktree. Selecting a commit shows
  its message, the files it changed, and a unified diff of the selected file (`git show`).
  Select a commit and choose **Create Worktree at Commit…** (also in its right-click
  menu) to check out that exact version in a new worktree. Choose **Commit (Detached
  HEAD)** to inspect it without a branch, or **New Branch** to develop from that commit.
  The location uses your configured worktree root; uncommitted changes stay in their
  current worktree unless you explicitly choose to move or copy them.
  Right-click a commit and choose **Create Branch from This Commit…** to create a
  local branch without checking it out or creating a worktree, or **Create Tag from
  This Commit…** to create a local tag. An optional tag message creates an annotated
  tag; leaving it blank creates a lightweight tag. Both use the selected commit's
  exact hash and refuse to overwrite an existing name. Neither action pushes to a remote.
- **Graph** — select **Graph** in the project sidebar and check the local or remote
  branches to compare. Colored paths show commits, divergence and merges across the
  selected histories, including shared ancestors and commits merged into them. Unrelated
  branch tips are omitted; only selected tips receive branch badges. Choices are remembered per
  repository, including an empty selection. Searching the branch picker does not change
  the selection. Select a commit to inspect its message, files and diff, or right-click
  for the same branch, tag and worktree actions as History. The initial 500 commits can
  be extended with **Load More**, up to 10,000; continuing history is identified at the
  boundary. Remote branches reflect the last fetch. Choosing branches never checks them out.
  A color legend above the graph maps history paths to selected branch names, with matching
  colors on branch badges. Merged paths use source branch names preserved in conventional
  Git or pull-request merge messages, including names of deleted branches. Matching local
  or remote refs supply names for custom merge messages. Branches sharing a path share a
  color; if no name can be recovered, the legend identifies the merge by its commit hash.
  The first visit selects the repository's default branch using the locally recorded remote
  HEAD, preferring a matching local branch. Without that information, conventional names
  such as `main` or `master` are preferred. Saved choices take precedence; **Default** restores
  the default branch selection. Layout is prepared in the background so the interface can
  remain responsive while history loads.
- **Merge / Rebase** — choose another local or remote-tracking branch and review the
  direction before starting: *Merge source into current* or *Rebase current onto base*.
  Rebase requires a clean worktree and explains that replayed commits get new IDs.
  Conflicts appear in Changes with resolution and abort actions, plus Continue and
  Skip Commit for a stopped rebase.
- **Git Assist** — the Merge / Rebase dialog diagnoses equal, ahead, fast-forward,
  diverged and unrelated histories. Fast-Forward rechecks the preview before running
  `git merge --ff-only`; remote comparisons use locally known refs and offer Fetch &
  Recheck. Optional Apple Intelligence explanations run on-device.
  Select a conflicted file in Changes and choose **Suggest Resolution…** to review
  an experimental on-device proposal using its ancestor and both index versions. The
  model may decline a conflict, and proposals that simply copy one changed side are
  rejected. Review is always required. **Apply & Stage**
  replaces only conflict blocks, preserves surrounding edits, and rejects stale
  file/index/HEAD state. It never commits or continues a rebase automatically.
  This first version supports small UTF-8 files modified on both sides, with up to four
  standard conflict blocks and 10 KB of combined input. Binary files, symlinks,
  generated lockfiles, additions/deletions and larger conflicts require manual resolution.
  AI suggestions require an eligible Mac, macOS 26+, and Apple Intelligence enabled;
  Git diagnosis and fast-forward continue to work without it.
- **Changes** — staged/unstaged/conflicted file lists, whole-file staging, a monospaced
  unified diff (working tree or index), and a commit editor. Rows multi-select with the
  ordinary ⌘-click and ⇧-click, and the context menu acts on everything selected — see
  below. Right-click an untracked file to add it (or its folder) to this worktree's
  `.gitignore`, or open **Ignore…** for the rest. Status reloads when the
  window becomes key (returning from an IDE) as well as after GitTrees operations and
  ⌘R.
- **Remotes** — add a remote, and fetch, pull and push against a chosen one, with
  tracking set on Push when the branch has no upstream. Git's stdout and
  stderr are shown verbatim.
- **Stash recovery** — Apply and **Stash, Pull & Re-apply** keep the original stash
  whenever restoration is incomplete, including untracked-file collisions and pull
  conflicts. Status and the stash list refresh on failure. An alert and a recovery
  notice identify the saved stash, with **Review Changes**, **View Saved Stash** and
  **Details…** actions. Git's diagnostics include paths that could not be restored,
  even when other files applied successfully. Dismissing the notice keeps the stash.
- **Commit identity** — shows who a commit would be authored as and where that came
  from, and can pin an identity on the repository. See below.
- **Pull requests** — create a pull request for the selected worktree's branch, look up
  a PR by number or URL, and approve or merge through the GitHub CLI. See below.
- **Workspace** — open a worktree in Finder, Terminal, IntelliJ IDEA, VS Code or Cursor
  via `NSWorkspace`; the preferred IDE is stored in Settings.

### Selecting changes

The file list is a normal macOS multiple selection: ⌘-click adds and removes rows,
⇧-click extends a range, and the range can cross the Staged and Changes sections.
Right-clicking inside the selection acts on all of it and right-clicking a row outside it
acts on that row alone, leaving the selection untouched. Stage, unstage, ignore and copy
all take however many rows are selected, in one Git invocation and one refresh, and the
menu says how many.

The diff pane shows a diff only for a single selected file; with several selected it says
so rather than showing an arbitrary one of them.

A selection survives a refresh, and follows a file that moves between the two sections —
staging four files keeps the same four rows selected, now in Staged. A path with no
changes left drops out of the selection.

Two details of the identity this rests on are worth stating, because both are easy to get
wrong. A partially staged file is *two* rows showing different diffs, so a row is
identified by its path **and** which side of the index it is on — identifying rows by the
file alone gives the list two rows with one identity and it then highlights whichever it
likes. And clicking a row that is already part of a multiple selection does not collapse
the selection onto it: SwiftUI's `List` has no equivalent of AppKit's mouse-up rule, and
the obvious fix — a tap gesture on the row — races the List's own click handling and
breaks plain clicking altogether. Click a row outside the selection, or ⌘-click, to get
back to one file.

### Ignore rules

The context menu on an untracked file can only guess: the file itself, or the one folder
directly above it. **Ignore…** opens a sheet for everything else — and shows what the
rule would hide before it is written.

- **Which rule.** The file, any folder on its path (`src/generated/api`, `src/generated`,
  `src`, chosen from a menu), that folder *wherever it appears* (`node_modules/` rather
  than `/app/vendor/node_modules/`), every file with the same extension, every file with
  the same name, or a pattern typed by hand.
- **Which file.** `.gitignore` is tracked, so a rule written there is committed and
  reaches everyone who clones the repository. `.git/info/exclude` never leaves the
  machine — the right place for a scratch directory or an editor's droppings that only
  you have. Git reads `info/exclude` from the *shared* git directory, so a local rule
  applies to every worktree of the repository; a file placed in a linked worktree's own
  `.git/worktrees/<name>/info/exclude` is simply never read.
- **What it catches.** The sheet lists the untracked files the rule would hide, and says
  so when it would hide none. Rather than reimplementing Git's matching — anchoring,
  `**`, character classes, directory-only rules — it asks Git for the untracked list
  twice, once with the candidate rule added, and reports the difference. Nothing is
  written to the worktree to do it.

Glob metacharacters in a path are escaped, so a file called `file[1].txt` is matched
literally, and a name starting with `#` or `!` is escaped when the pattern is unanchored
and those characters would start a comment or a negation.

### Moving changes into a worktree

Work usually starts in whichever worktree is already open, and only then turns out to
want a branch of its own. **Move Changes to New Worktree…** (⇧⌘M, the Repository menu, or
a worktree's context menu) creates the branch and worktree and carries the uncommitted
work across — *Move* empties the source worktree, *Copy* leaves it as it was. The option
also appears in the New Worktree sheet whenever the current worktree is dirty.

The transfer goes through the stash, because it is the only mechanism that reproduces the
whole working state: staged and unstaged changes kept apart, and untracked files
included. The order is deliberate — stash, create the worktree, apply, and only then drop
the stash entry:

- If the worktree cannot be created, the changes are put straight back and the stash
  entry is dropped, leaving the source exactly as it was.
- If they cannot be applied, the entry is **not** dropped and the error names the stash
  commit that still holds them.
- The new branch starts at the source worktree's own commit by default, which is the
  start point that cannot conflict. Choosing another is allowed, with a warning.

### Safe removal

A worktree with local changes is never removed by default. GitTrees runs `git status`
first and, if anything would be lost, shows what it found and requires an explicit
opt-in before passing `--force`.

### Remotes

**Add Remote…** (Repository menu, the toolbar's remote menu, or the Repository tab) runs
`git remote add <name> <url>`. `origin` is offered as the name for a repository that has
none yet. Renaming, changing a URL and removing a remote are still command-line work —
this exists so a repository created with `git init` here can be connected to something,
which otherwise left Push with nowhere to go.

A picker appears beside Fetch/Pull/Push once a repository has more than one remote, and
the choice is remembered per repository.

- **Automatic** fetches all remotes. Pull uses the configured upstream. Push checks
  `branch.<name>.pushRemote`, then `remote.pushDefault`, then the branch remote,
  then the only remote or `origin`. With multiple remotes and no default, pick one.
- **Naming a remote** overrides the remote for all three commands. Pull and Push
  use the configured upstream branch on its own remote and the local branch name
  on a different remote. Switching remotes leaves existing tracking intact.

Push and Force Push target one explicit branch even with custom push refspecs.
The Repository tab and Add Remote sheet show the fetch URL and all effective push
URLs. Ordinary Push sends to every configured push URL. Force Push requires one
push URL and a fetched commit to review for its lease.

### Commit identity

The commit bar shows the identity a commit would carry (`as Dev <dev@example.com>`), and
Commit is disabled with a warning when `user.name` or `user.email` is missing — rather
than letting Git reject the commit after the message has been written. The Repository tab
reports whether the identity is set on the repository or inherited from your global
configuration, and can pin one with `git config --local`. That config lives in the shared
git directory, so it applies to **every worktree of the repository** — the UI says so,
because with several worktrees open that is easy to get wrong. Your global
`~/.gitconfig` is never modified, and *Use Global Identity* clears the pin.

### New worktree paths

New worktrees are suggested under a `.worktrees` directory beside the repository, with
conventional prefixes (`feature/`, `bugfix/`, `fix/`, `chore/`, …) stripped from the
directory name:

```
Repository:    ~/Development/nalcus/summit
Worktree root: ~/Development/nalcus/.worktrees
Branch:        feature/zpl-templates
Suggested:     ~/Development/nalcus/.worktrees/zpl-templates
```

The repository name is not a level of its own: repositories sharing a parent share the
`.worktrees` directory, and the branch directory inside it is what names the checkout.

The suggestion updates as you type and can be overridden; the root is configurable per
repository on the Repository tab.

Selecting a remote branch and choosing **Create Worktree…** fills in a local branch
name and a path under that root. The new branch starts at the selected remote ref and
tracks it. If the local name already exists, the sheet suggests a free name such as
`main-worktree`, preserving the existing branch and its worktree.

The New Worktree sheet also offers, checked by default, to add the root's directory name
(`.worktrees/`) to `.git/info/exclude` — written only if the worktree is really created,
and only when that line is not already in the file, so the checkbox disappears once it
is. The rule follows whatever the root is actually called, so a repository pointed at a
differently named root gets a rule that matches it. With the default root, which sits
beside the repository and outside its work tree, the rule changes nothing today; it
covers a root configured inside the repository, where Git would otherwise report every
worktree in it as untracked. The sheet says which of the two applies.

### Pull requests (GitHub CLI)

GitTrees drives the [GitHub CLI](https://cli.github.com) rather than talking to the
GitHub API itself — gh already owns authentication, so there are no tokens to manage in
the app. Point Settings → GitHub at the `gh` binary (the common Homebrew and MacPorts
locations are probed by default); the section shows, live, whether gh is installed and
which account it is signed in as.

**Pull Requests…** in the Repository menu or **Pull Request…** in the worktree toolbar
opens the pull request sheet. When creating a PR, the selected worktree's checked-out
branch is the head. You choose the base, edit a title (prefilled from the last commit)
and body, and optionally mark it as a draft. The command runs in that worktree.

```
gh pr create --title <t> --body <b> --base <base> --head <branch> [--draft]
```

Preconditions are shown up front rather than surfaced as a failure after you have
written a description: gh must be installed and signed in, the repository needs a GitHub
remote, and the branch must have been pushed. When a pull request is already open for the
branch, the sheet shows it. Pick any open PR in the repository from the sidebar, or
enter a PR number or paste a GitHub PR URL and choose **View PR**. **Open in Browser**
opens the displayed PR on GitHub.

The selected PR shows its changed files and a per-file diff. Select a file to review
additions and deletions, or use **View Files on GitHub** when GitHub supplies only a
partial patch or the file is binary.

The **Checks** tab lists CI results with failures first. Select a failed GitHub Actions
job to see its failed steps and published failure annotations, then choose **Failed-step
Log** or **Full Log** to read the output in GitTrees. Checks from other CI providers
link to the provider’s details when available.

For an open PR that's ready for review, **Approve** submits a GitHub approval using
the signed-in account. GitHub requires a different account from the PR author.
**Merge…** offers a merge commit, squash, or rebase. After you confirm, GitHub applies
the repository's merge rules, including required checks and merge queues.

Signing in (`gh auth login`) and enterprise-host configuration stay in the terminal,
where gh's own interactive flow belongs; GitTrees never runs interactive gh commands.

## Not in this version

GitLab integration, issue tracking, interactive rebase, merge editor,
hunk or line staging, submodules, LFS, SSH keys, credential UI, cloning, signing
configuration, bisect, reflog, blame, and tag deletion/pushing.
Stashes support creating, listing, applying and deleting; there is no separate Pop action. The
architecture leaves room for these; the scope deliberately does not include them.

## Building

Requires macOS 14+ and the Xcode command line tools.

```bash
swift build
swift test
```

To produce a runnable `.app` bundle (SwiftPM emits a bare executable; macOS needs a
bundle with an `Info.plist` for a Dock icon, menu bar and open panels):

```bash
./Scripts/build-app.sh
```

The bundle is written to `.build/GitTrees.app`. Pass `debug` to bundle a debug build.
The icon is taken from `Resources/AppIcon.png` if present, otherwise `image.png` in the
project root, and converted to an `.icns` with `sips` and `iconutil`.

## Layout

```
Sources/
  GitTreesCore/          no SwiftUI — usable from tests
    Models/              Repository, Worktree, Branch, FileChange, CommitSummary,
                         CommitDetail
    Git/                 GitClient, GitCommand, GitProcessRunner, GitError,
                         WorktreeParser, StatusParser, BranchParser,
                         CommitDetailParser
    Services/            RepositoryService, PreferencesService,
                         WorkspaceLauncher, WorktreePathSuggester
  GitTrees/              the application
    App/                 GitTreesApp, menu commands, window configuration
    Views/               MainView, RepositorySidebar, WorktreeList, BranchList,
                         WorktreeDetailView, ChangesView, DiffView, CommitView,
                         HistoryView, BranchInfoView, NewWorktreeSheet,
                         NewWorkspaceSheet, RemoveWorktreeSheet, IgnoreSheet,
                         PreferencesView
Tests/GitTreesCoreTests/
```

## Tests

Two layers:

- **Selection suite** covers the identity the Changes list selects by: a partially staged
  file as two rows, conflicted and untracked entries on the working-tree side only, and a
  selection following a file across the index or dropping out when the path is committed.
- **Parser suites** run against fixtures captured verbatim from real repositories
  (`git worktree list --porcelain -z | tr '\0' '|'`), covering the main worktree,
  linked worktrees, detached/locked/prunable state, paths with spaces, non-ASCII branch
  names, and modified/staged/untracked/renamed/deleted/conflicted status entries,
  plus commit metadata and `name-status -z` file lists.
- **Integration suite** drives the real `git` binary in throwaway repositories, which is
  the only way to prove the argument vectors are ones Git accepts: `git init` on a
  folder with existing content, creating a new workspace folder with `git init` and a
  remote, worktree lifecycle,
  branch-already-checked-out refusal, switching the main worktree's branch, pruning, staging on an unborn HEAD, diffs, commits,
  ignoring an untracked path via `.gitignore`, a local exclude proving Git reads it from
  the shared git directory, previewing a rule without writing anything, and the stash
  round trip that carries staged, unstaged and untracked work into a new worktree,
  inspecting a commit's files and patch (including the root commit and a rename),
  hook enforcement, merge conflicts, the dirty-removal guard, identity round-trips across
  linked worktrees, adding remotes, publishing a branch to a remote that is deliberately
  not called `origin`, and the whole init → commit → add remote → publish path end to end.
  The GitHub CLI layer is covered by a mock runner (exact `gh` argument vectors, and
  decoding gh's real `pr view --json` payload) plus, where gh is installed, live checks
  that `auth` and a `pr view` lookup behave and never crash.
- **Service suite** drives `RepositoryService` itself against real repositories, for the
  creation paths that are a sequence rather than a command: moving changes into a worktree
  stashes, creates, applies and drops, and the ordering is the whole safety story. It
  covers the move, the copy, the plain creation that leaves the changes alone, the
  failure that has to put them back, and the worktree-root ignore rule — written once,
  and not at all when the worktree was never created.

## Notes

- Settings can point at a different `git` (for example `/opt/homebrew/bin/git`).
- `GIT_TERMINAL_PROMPT=0` is set so a missing credential fails fast instead of hanging
  on a prompt that has no terminal to appear on.
- Concurrency: Git runs off the main actor; all UI state is main-actor isolated. A
  destructive operation claims its worktree first, so two cannot overlap on one path.
- A working directory that has vanished is rejected before `Process.run()`, which
  otherwise raises an Objective-C exception that Swift cannot catch — the case a worktree
  deleted from under the application would hit.
- SwiftUI presents only one of several same-kind presentation modifiers attached to a
  single view. Every modal in the window therefore goes through one `.sheet(item:)`
  driven by `ActiveSheet`, and each `.fileImporter` is attached to the button that opens
  it, rather than stacking modifiers and having all but the last silently do nothing.
