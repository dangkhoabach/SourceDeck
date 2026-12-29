# SourceDeck

![Picking two lines in a diff and staging only those](docs/screenshots/stage-lines.webp)

A native macOS Git client for daily work, built to replace Sourcetree for
the things it is actually used for: seeing what changed, staging files, hunks
and single lines, reading diffs, committing, pushing and pulling, and reading
history — across every repository at once from one dashboard.

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/workingcopy-dark.webp"><img src="docs/screenshots/workingcopy-light.webp" alt="Working copy: staged files, a diff with lines picked for staging, and a commit message in the house format"></picture>

Three things set it apart from a general-purpose client:

- **Commit messages in one house format.** A `+ Keyword +` header, ` - detail`
  lines and `  + sub-detail` lines, with no blank line after the header. The
  composer builds that structure byte for byte, previews exactly what will be
  sent, and refuses a message that breaks the format or carries an AI
  attribution line.
- **A check before every commit.** Staged `.env` files, private keys,
  `Local.xcconfig` and API keys in added lines are listed before the commit
  goes through; unstaging them is the default answer.
- **Every repository on one screen.** Which ones have changes, what is ahead
  or behind, fetch them all with one click.

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/sensitive-dark.webp"><img src="docs/screenshots/sensitive-light.webp" alt="A staged .env file and a password in the code stop the commit"></picture>

## What it does

- **Avatars** for repositories, round like a contact's: the initials of the
  name on grey, or a picture or logo chosen from the repository's menu in the
  sidebar or on the Dashboard.
- **Dashboard** of every added repository, sorted by what is left to do: the
  ones that need you, the ones a single step away, and the ones in sync. A
  rail of dots shows where each stands (on the remote, on this Mac, not
  committed), and its button does the next step: resolve, commit, pull, push
  or publish. Refresh all, fetch all, pull all, automatic fetch. Add a
  repository by cloning it from a URL, choosing a folder, dropping it on the
  sidebar or scanning a folder for repositories.
- **Languages** of each repository as GitHub shows them: a coloured bar with
  each language's share above the tabs, and a thin one on every Dashboard
  card. Counted on the Mac from the files at HEAD of the branch checked out,
  with GitHub Linguist's rules: vendored, documentation and generated files,
  data (JSON, YAML) and prose (Markdown) don't count, `linguist-*` attributes
  in `.gitattributes` apply, and languages under 1% go into Other. Read again
  whenever HEAD moves; works offline and for any host. Linguist's Bayesian
  classifier isn't included: a file its rules can't settle counts as the
  language the repository has most of.
- **Menu bar panel** with the same list in short: each repository's rail and
  its next step, one click to open it.
- **Working Copy** (⌘1): Staged and Changes lists with a checkbox per file,
  rename and conflict markers, a filter, and files that look like secrets
  marked "secret". Shown as a flat list or as a tree of folders that open and
  close, with a checkbox per folder that stages everything under it. The diff
  stages, unstages or discards a whole hunk or only the lines picked in its
  gutter; changed words are marked inside a line; context and whitespace can
  be changed. The files you pick can be stashed on their own, from their menu,
  and so can a hunk or picked lines, from the diff: everything else keeps its
  contents and stays staged as it was, and one click takes it back. The list
  follows changes made in other apps within a second, and stays quiet while a
  build writes into ignored folders.
- **Conflicts** settled side by side: every conflict in a file shows what the
  other side has, what is on this Mac and what both started from, named by
  what they are (a branch, your commit, the stash) and never "ours" and
  "theirs", which a rebase swaps. Take one side, both, or neither; use both
  changes when they fit into the same lines, shown before it is used; or type
  the lines. "Save and Stage" writes the file only when nothing is left open,
  and every change git merged by itself stays in. Deleted, renamed, binary and
  other files that can't be settled by lines get a choice for the whole file.
  Works for a merge, rebase, cherry-pick, revert and stash; a rebase goes on
  from the same place. All of it has keys, in the Conflict menu, and ⌘Z.
- **Commit composer**: keyword menu, an outline of details and sub-details
  (⏎ adds one, ⇥ / ⇧⇥ change its level), raw text when preferred, the reason
  Commit is greyed out, amend while the last commit is still local, push after
  commit. Drafts are kept per repository across launches.
- **Commit signing**: a seal beside Commit shows whether this repository's
  commits are signed, and opens the rest: which key, a test that signs without
  committing, and turning SSH signing on or off for this repository with the
  commands it runs shown first. A key can come from `~/.ssh` or an SSH agent.
  An existing GPG or S/MIME setup is used as it is. When signing fails, the
  app says why and what to do; the message you wrote stays.
- **Signatures in History**: signed commits carry a mark, checked in the
  background: verified, signed by someone other than the committer, by a key
  you don't know, changed since, expired or revoked. Whom you trust is git's
  own allowed signers file if you have one, or a list the app keeps, which you
  add to from a commit.
- **History** (⌘2): 200 commits at a time, refs by kind, search by message,
  author or path, each commit's files (list or tree) and diff, copy SHA or
  message, open on GitHub, reuse a message. A graph of branches and merges
  beside the commits. Any branch's history, every branch's at once, or one
  file's, followed through renames. A commit's menu checks it out, branches
  or tags it, cherry-picks it from another branch, reverts it (staged, with
  the message finished in the composer) or resets the branch to it (Soft,
  Mixed, or Hard after stashing every change). A file's menu shows its
  history, its blame, or that version compared with the working copy,
  opened, saved or restored.
- **Branches** (⌘3): switch (stashing changes first when asked), create from
  HEAD, merge into the current branch (a fast-forward when possible,
  otherwise staged for the composer), rename, delete merged branches; stash,
  look inside a stash, apply, pop and drop, and put back the one just dropped;
  tags made, pushed and deleted. One file of a stash can be applied by itself:
  what was committed or edited since stays, and changes to the same lines can
  be merged as a conflict once the file is committed.
- **Fetch, Pull, Push** with git's own output in a log (⌥⌘L) and a one-line
  explanation of each failure. A branch that was never published asks before
  its first push. Pull and Push show how many commits they would bring or
  send. Every repository, opened or not, fetches in the background once its
  last fetch, from here or anywhere else, is over 10 minutes old (Settings:
  off, or 5 to 60 minutes), except offline or in Low Power Mode; the
  repository on screen after 5 minutes, when it is opened or the app or the
  menu bar panel comes to the front. A fetch, pull or commit made in
  Terminal or an editor shows within a second, and the sidebar shows
  the commits to pull (↓) and to push (↑). When the last fetch was is shown
  above the files and in the tooltip of the Dashboard's rail. Behind
  its upstream, the branch's History lists the commits a pull would bring,
  marked ↓.
- **Pull All** on the Dashboard fast-forwards every repository that is only
  behind its remote, whatever pull mode Settings has, and shows how many it
  would. A repository with commits of its own, or a merge or rebase half
  done, is left alone; where a file being edited would be overwritten, git
  refuses and nothing changes. A line above the cards then counts what was
  pulled, skipped and failed, with the names in each count's tooltip.
- **Push All** first lists the commits each repository is ready to send (the
  newest ten, and how many more), then pushes the repositories left ticked. One
  that got another commit while the list was open is skipped. Left alone, and
  named under the list: a repository with commits to pull or something half
  done, and a branch that isn't on `origin` under its own name.
- **Sign In** when an HTTPS remote wants an account: push, pull, fetch or
  clone asks for a username and a password or access token, hands them to
  git's credential helper (the Keychain), and runs again. A wrong password is
  asked for again; Fetch All, Pull All, Push All and the automatic fetch never
  ask, and one sign-in fetches the other repositories waiting on the same host.
  **Settings › Accounts** lists the HTTPS hosts of your repositories, who is
  signed in to each, with Sign In and Sign Out.
- English and Vietnamese, light and dark.

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/history-dark.webp"><img src="docs/screenshots/history-light.webp" alt="History with a commit's message, files and diff"></picture>

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/signatures-dark.webp"><img src="docs/screenshots/signatures-light.webp" alt="History with a mark on every signed commit: verified, signed by someone else, by an unknown key, changed since"></picture>

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/signing-dark.webp"><img src="docs/screenshots/signing-light.webp" alt="Commit signing: on for this repository with an SSH key, and the test says it works"></picture>

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/conflict-dark.webp"><img src="docs/screenshots/conflict-light.webp" alt="A conflict with the version before, on the remote and on this Mac side by side"></picture>

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/stash-dark.webp"><img src="docs/screenshots/stash-light.webp" alt="Inside a stash: three files, one of them just applied, with Undo"></picture>

**Not here, on purpose:** starting a rebase. One started in Terminal, or by a
pull set to rebase, is shown with its step, Continue and Abort. Open In offers
Finder, Terminal and the installed editors.

## Safety

- Nothing is thrown away without a confirmation that names the files.
  Untracked and newly added files that are discarded go to the Trash.
- Choices made in a conflict change nothing in the repository until the file is
  saved. They are kept as a draft, so they are there again after quitting; a
  file edited in another program meanwhile is copied to the app's folder in
  Application Support before it is replaced (kept 30 days); and a settled
  file can go back to its conflict until the commit.
- A hunk or lines leave the working copy only once the stash is in git's list.
  What is staged isn't touched.
- Stashing some files moves the staged changes of the others out of the way for
  a moment, because git would take them too. They are noted on disk first, and
  staged again should the app or git end in between.
- No force push, no `git clean`, no `branch -D`. A hard reset only comes from
  Reset to Here › Hard, asked twice, with every change stashed first. The app
  never commits, pushes or creates a branch on its own; a revert or merge it
  starts waits for the composer's commit.
- The app never edits `~/.gitconfig`. The only settings it writes are those for
  signing (`gpg.format`, `user.signingkey`, `commit.gpgsign`, `tag.gpgsign`), in
  the `.git/config` of the open repository, when you click Turn On or Turn Off
  and after showing the exact commands. Turning off puts back what was there.
- It never reads a private key, never skips signing where it is on, and offers
  no way to commit without it.
- Hooks run on every commit (`--no-verify` is never used).
- git never prompts: missing credentials fail at once with git's own message,
  and the app asks instead (HTTPS). The account goes to git's own credential
  helper on its stdin, the way Terminal saves one; the app keeps no copy and
  never logs the password. SSH keys and passphrases stay with ssh and its agent.
- A lock left by another git process is waited out once (300 ms) before it is
  reported.

## Keyboard

| Keys | Action |
|---|---|
| ⌘0 · ⌘1 · ⌘2 · ⌘3 | Dashboard · Working Copy · History · Branches |
| ⌘R | Refresh |
| ⇧⌘F · ⇧⌘L · ⇧⌘P | Fetch · Pull · Push; on the Dashboard, Fetch All · Pull All · Push All |
| ⌘⏎ · ⇧⌘⏎ | Commit · Commit and push |
| Space | Stage or unstage the selected files |
| ⌘⌫ | Discard the selected files (asks first) |
| ⌘F | Filter files, or search history |
| ⌘N · ⌘O · ⇧⌘O | Clone a repository · Add a repository · Scan a folder |
| ⌥⌘L | Show or hide the git output |

## How it works

The app runs the `git` already on the Mac (`/usr/bin/git`, changeable in
Settings) and parses its machine-readable output; it does not embed its own
Git. Your `.gitconfig`, global ignore file, hooks and credential helper
(`osxkeychain`) apply exactly as they do in Terminal. Hooks get the `PATH` of
your login shell, so a hook that runs `node` from nvm works.

Measured on the development Mac (Apple M3 Pro): status, a page of history and a 5,000-line diff of
`swift-nio` (3,082 commits) each take under 45 ms; a clean `xcodebuild` inside
the open repository costs the app 0.3 % CPU on average.

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-dark.webp"><img src="docs/screenshots/dashboard-light.webp" alt="Dashboard"></picture>

## Requirements

- macOS 14+.
- git 2.30 or later — the one that comes with Xcode or the Command Line Tools
  (`xcode-select --install`) is fine.

## Install

Download the latest version from
[apps.dangkhoabach.vn/dkb-source-control](https://apps.dangkhoabach.vn/dkb-source-control).

The app is signed with a self-signed certificate, not an Apple Developer ID, so macOS blocks
the first launch. Open it once from **System Settings → Privacy & Security → Open Anyway**.
Updates then arrive through **Check for Updates…** ([Sparkle](https://sparkle-project.org/),
signed with EdDSA).

SourceDeck was called DKB Source Control up to version 1.0.4. It is the same app with the same
bundle identifier, so an installed copy keeps its repository list, drafts and updates.

## Build from source

Requirements: Xcode 26 or later.

```bash
cp Local.xcconfig.example Local.xcconfig   # ad-hoc signing, enough to build and run
./scripts/create-signing-cert.sh           # or: a stable self-signed identity
open SourceDeck.xcodeproj
```

Swift 6 / SwiftUI. The `.xcodeproj` is committed (`project.pbxproj` and the
shared scheme); the app and test folders are synchronized groups, so new
source files need no project edit. `Local.xcconfig` — gitignored, just
`CODE_SIGN_IDENTITY` — is the project's base configuration, so the build fails
until that file exists. The self-signed certificate keeps the app's identity
stable across builds, which keeps a macOS folder-access grant (for a
repository on the Desktop or in Documents) from being asked again after every
rebuild.

`SourceDeckCore` is a headless Swift package (git process runner,
parsers, patch building, commit message rules, GRDB storage). Both test
suites run on throwaway repositories with the real git and SSH keys made for
the test. A Mac doesn't come with `gpg`, so most of its tests use a stand-in,
and five more run with the real one where Homebrew has installed it:

```bash
cd SourceDeckCore && swift test                                        # 368 tests
xcodebuild -project SourceDeck.xcodeproj -scheme SourceDeckApp test    # 93 tests
```

The only third-party dependency is [GRDB](https://github.com/groue/GRDB.swift),
for the list of added repositories and the commit drafts.

## Releasing

`./scripts/release.sh <version>` tests, builds a signed universal app, then a
DMG and Sparkle signature for each chip into `release-output/`; the DMGs are published
through admin.dangkhoabach.vn, and the installed app finds it with Check for
Updates… (once a day if allowed). `./scripts/install-local.sh` installs a
build into `/Applications`. See [`docs/release.md`](docs/release.md).

## Forking

Change these before you ship your own build, so it neither replaces itself with the official
release nor shares its data:

- `PRODUCT_BUNDLE_IDENTIFIER` in the Xcode project.
- `SUFeedURL` and `SUPublicEDKey` in `SourceDeckApp/Info.plist` (generate your own key with
  Sparkle's `generate_keys`).

## Security

Please report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

## Contributing

Issues are welcome. This is a personal project, so pull requests are read but may not be
merged.

## License

[MIT](LICENSE) for the source code. The SourceDeck name, app icon and logo are not covered by
the license; use your own for a fork.

The language names, colours and detection rules come from
[GitHub Linguist](https://github.com/github-linguist/linguist) (MIT), copied by
`scripts/update-linguist.rb`; its license is in
`SourceDeckCore/Sources/SourceDeckCore/Resources/linguist-LICENSE.txt` and ships inside the app.
