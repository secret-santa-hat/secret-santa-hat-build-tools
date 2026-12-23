# Secret Santa Hat Build Tools

Release tooling for the Secret Santa Hat JavaScript repositories. Ships the
`ssh-release` command, a JS-tailored port of the `gcrq`
(`git_create_release_quiet`) bash flow, so every repo releases the same way
without depending on a personal shell profile.

## What it does

Running `ssh-release` from a repo on the `development` (or `hotfix`) branch:

1. Verifies the branch and that `CHANGELOG.md` has a
   `## [NEXT_VERSION] - [UNRELEASED]` section at the top.
2. Bumps the version (interactive menu, or `patch`/`minor`/`major`/`hotfix`):
   - `package.json`
   - `public/manifest.json` (if present)
   - any file containing the `[NEXT_VERSION]` placeholder
3. Commits the bump, then rewrites the changelog `NEXT_VERSION` header to the
   new version and date and commits that.
4. Pushes, creates a `release/<version>` branch, and tags `v<version>`.
5. Creates a GitHub release from the changelog notes and appends a
   **Full Changelog** compare link.
6. Merges the release branch into the default branch (`main`/`master`) and
   pushes it.
7. Re-seeds a fresh `NEXT_VERSION` changelog section and resets
   `public/sw.js` `APP_VERSION` back to `[NEXT_VERSION]`, then returns to the
   working branch.

JSON edits are done with `node` (always present in a Node project), so `jq` is
not required.

## Requirements

- **git**
- **gh** (GitHub CLI), authenticated: `gh auth login`
- **bash** — Git Bash on Windows; already present on macOS/Linux
- **node** — provided by the project itself

Check everything with:

```bash
ssh-release --check-tools
```

## Install

```bash
# yarn (classic)
yarn add --dev @secret-santa-hat/build-tools

# npm
npm install --save-dev @secret-santa-hat/build-tools
```

After install, wire the `release` script into the project:

```bash
npx @secret-santa-hat/build-tools setup          # interactive
npx @secret-santa-hat/build-tools setup --force  # no prompts
```

This sets `"release": "ssh-release"`. Any existing custom release script is
backed up as `release-backup`.

## Pre-release checks (`preflight`)

Keep each repo's pre-flight checks (tests, lint, build, ...) in a `preflight`
script. `ssh-release` runs it itself, **with the output captured** — a single
line on success, the full output only when it fails. Name it `preflight`, not
`prerelease`: a `prerelease` script is a yarn/npm lifecycle hook that runs
verbosely in a separate process *before* `ssh-release`, so its output cannot be
quieted.

```jsonc
{
  "scripts": {
    // repo-specific checks, run quietly by ssh-release before the release
    "preflight": "yarn maintenance && yarn test:unit",
    // the shared release flow
    "release": "ssh-release"
  }
}
```

```bash
yarn release          # runs preflight (quiet), then the interactive release
yarn release --dry-run
```

### Skipping checks on an unchanged tree

A passing `preflight` run started by `ssh-release` (including `--dry-run`)
records a fingerprint of the working tree in `.git/ssh-release/preflight-passed`.
The fingerprint covers every tracked and untracked, not ignored file as it sits
on disk, committed or not, except `CHANGELOG.md`. When the next release finds
the same fingerprint, it asks before running the checks:

```
  No code has changed since the pre-release checks passed (2026-12-18 11:24, 214s).
  Skip the pre-release checks? [y/N]
```

Any other answer runs the checks. Files that changed while the passing run was
in progress (a build that rewrites a tracked file, or an edit made during the
run) are listed above the question. Without a terminal the checks always run.
Running `yarn preflight` directly records nothing; run `yarn release --dry-run`
to run the checks ahead of a release.

## Dependency audit

Before the pre-release checks, every release (a dry run included) audits the
production dependencies: `yarn audit --groups dependencies`, or
`npm audit --omit=dev` in an npm project. The release stops on any HIGH or
CRITICAL advisory that has a fixed version, the same rules the release image
scan applies in CI (`trivy --severity HIGH,CRITICAL --ignore-unfixed`), so an
advisory is caught before the tag is pushed rather than after.

```
  Checking production dependencies for advisories... ❌

3 fixable HIGH or CRITICAL advisories in the production dependencies. The release image scan would fail on them.

  HIGH  axios  fixed in >=1.21.0  ( GHSA-6746-99mh-37fc, CVE-2026-139876 )
        via twilio>axios
        axios: Prototype-polluted unsubscribe causes an uncaught exception in fetch signal cleanup
```

- The audit is never skipped with the preflight checks: an advisory published
  today fails a lockfile that passed yesterday.
- An advisory listed in `.trivyignore` (by CVE or GHSA id) is skipped, so one
  file decides what ships anyway, here and in CI.
- To fix, update the package, or pin the fixed version in `resolutions` (yarn)
  or `overrides` (npm).
- `SSH_RELEASE_SKIP_AUDIT=1` skips the audit, for when the registry cannot be
  reached.

## Usage

```bash
ssh-release                 # interactive version selection
ssh-release patch           # 1.0.0 -> 1.0.1
ssh-release minor           # 1.0.0 -> 1.1.0
ssh-release major           # 1.0.0 -> 2.0.0
ssh-release hotfix          # 1.0.0 -> 1.0.0.1
ssh-release --dry-run minor # preview without making changes
ssh-release --check-tools   # verify git + gh
ssh-release --help
```

Because `release` passes arguments through, `yarn release patch` and
`yarn release --dry-run` work too.

## Configuration

Optional. Copy `bin/config/release.conf.example` to `bin/config/release.conf`
inside the installed package to override defaults:

- `SSH_RELEASE_MAIN_BRANCH` — the branch releases merge into (auto-detected as
  `main`, then `master`, when unset).

## Notes

- Releases are allowed only from `development` or `hotfix`.
- The version bump commit runs `git add .`, so the working tree should hold
  only what you intend to ship.
- The re-seeded `NEXT_VERSION` changelog section and the `sw.js` reset are left
  uncommitted on the working branch, ready for the next cycle.
