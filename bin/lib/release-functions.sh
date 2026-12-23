#!/bin/bash

# The release orchestrator for secret-santa-hat-build-tools.
#
# Ported from git_create_release_quiet (gcrq). Given a JS project on the
# development or hotfix branch with a NEXT_VERSION changelog section, it bumps
# the version, finalizes and re-seeds the changelog, tags and pushes a release
# branch, publishes a GitHub release, merges into the default branch, and
# leaves the working branch ready for the next cycle.
#
# Honors DRY_RUN (set by the --dry-run flag): when true, it performs every
# read-only check and computes the target version but makes no changes.

# Clean, intentional abort. Clears the ERR trap first so a controlled failure
# does not print the "failed unexpectedly" backstop message, then exits.
function _release_abort() {
    trap - ERR 2>/dev/null || true

    exit 1
}

# Remove untracked files that the release branch adds with identical content.
# On Windows, `git checkout` only warns when it cannot delete a file another
# process holds open (an editor, a dev server watching `public/`), so a file
# the release adds can survive the switch to the default branch as an
# untracked copy and block the merge. A byte-identical copy loses nothing when
# removed; a copy that differs is left in place for git to report.
#
# @since  [NEXT_VERSION]
function _release_clear_identical_untracked() {
    local release_ref="$1"
    local path

    while IFS= read -r path; do
        if [ -z "$path" ] || [ ! -f "$path" ]; then
            continue
        fi

        if git ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
            continue
        fi

        if [ "$( git hash-object -- "$path" )" = "$( git rev-parse "$release_ref:$path" 2>/dev/null )" ]; then
            rm -f -- "$path"
            echo "    - Removed leftover untracked copy of $path (identical to the release)."
        fi
    done < <( git diff --name-only --diff-filter=A HEAD "$release_ref" )
}

# Print a content fingerprint of the working tree: the git tree id of every
# tracked and untracked, not ignored file as it sits on disk, committed or not.
# Built in a copy of the index so the real index is never touched; the copy
# keeps the stat cache, so only files that changed are read again.
# CHANGELOG.md is left out: no check reads it, and entries are often added
# between a passing run and the release.
#
# @since  [NEXT_VERSION]
function _preflight_fingerprint() {
    local git_dir tmp_index tree

    git_dir=$( git rev-parse --absolute-git-dir 2>/dev/null ) || return 1
    tmp_index="$git_dir/ssh-release-fingerprint.index"

    rm -f -- "$tmp_index"

    if [ -f "$git_dir/index" ]; then
        cp -- "$git_dir/index" "$tmp_index" || return 1
    fi

    tree=$(
        export GIT_INDEX_FILE="$tmp_index"

        git add -A -- . >/dev/null 2>&1 \
            && git rm -r -q --cached --ignore-unmatch -- CHANGELOG.md >/dev/null 2>&1 \
            && git write-tree 2>/dev/null
    )

    local status=$?

    rm -f -- "$tmp_index"

    if [ "$status" -ne 0 ] || [ -z "$tree" ]; then
        return 1
    fi

    echo "$tree"
}

# Path of the file that records the last passing preflight run. It lives in
# the git directory, so it is per clone and never committed.
#
# @since  [NEXT_VERSION]
function _preflight_record_path() {
    local git_dir

    git_dir=$( git rev-parse --absolute-git-dir 2>/dev/null ) || return 1

    echo "$git_dir/ssh-release/preflight-passed"
}

# Record a passing preflight run: the fingerprint of the tree after the run,
# when it finished, how long it took, and the files that changed while it ran
# (a build that rewrites a tracked file, or an edit made during the run).
#
# @since  [NEXT_VERSION]
function _preflight_record_pass() {
    local before="$1"
    local started="$2"
    local after record changed

    after=$( _preflight_fingerprint ) || return 0
    record=$( _preflight_record_path ) || return 0

    changed=""
    if [ -n "$before" ] && [ "$before" != "$after" ]; then
        changed=$( git diff-tree -r --name-only "$before" "$after" 2>/dev/null | paste -sd ',' - )
    fi

    mkdir -p -- "$( dirname -- "$record" )" || return 0

    {
        echo "tree=$after"
        echo "finished=$( date +%s )"
        echo "seconds=$(( $( date +%s ) - started ))"
        echo "changed=$changed"
    } > "$record"
}

# When the tree is unchanged since the last passing preflight run, say so and
# ask whether to skip the checks. Returns 0 only when the answer is yes. Never
# asks without a terminal to answer on, and the default answer is no.
#
# @since  [NEXT_VERSION]
function _preflight_offer_skip() {
    local current="$1"
    local record tree finished seconds changed key value

    if [ -z "$current" ] || [ ! -t 0 ]; then
        return 1
    fi

    record=$( _preflight_record_path ) || return 1

    if [ ! -f "$record" ]; then
        return 1
    fi

    while IFS='=' read -r key value; do
        case "$key" in
            tree) tree="$value" ;;
            finished) finished="$value" ;;
            seconds) seconds="$value" ;;
            changed) changed="$value" ;;
        esac
    done < "$record"

    if [ "$tree" != "$current" ]; then
        return 1
    fi

    local when
    when=$( date -d "@$finished" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "an earlier run" )

    echo "  No code has changed since the pre-release checks passed ($when, ${seconds:-?}s)."

    if [ -n "$changed" ]; then
        echo "  Files that changed while those checks ran: ${changed//,/, }"
    fi

    local answer
    read -r -p "  Skip the pre-release checks? [y/N] " answer

    case "$answer" in
        y|Y|yes|YES|Yes)
            echo "  Pre-release checks skipped."

            return 0
            ;;
    esac

    return 1
}

# Run the project's `preflight` script (tests/lint/build) with its output
# captured: a one-line pass on success, the full output on failure. This
# replaces the yarn/npm `prerelease` lifecycle hook, whose verbose output ran
# in a separate process before ssh-release and so could not be quieted here.
# A passing run is recorded with a fingerprint of the tree; when the next
# release finds the same tree, it offers to skip the checks.
# Returns 0 when there is no preflight script, it passes, or it is skipped;
# 1 when it fails.
function run_preflight() {
    local pm
    pm=$(get_package_manager_for_project)

    # Nothing to do when the project defines no preflight script.
    if ! node -e "const s=(require('./package.json').scripts)||{}; process.exit(s.preflight?0:1)" 2>/dev/null; then
        return 0
    fi

    local before started
    before=$( _preflight_fingerprint || true )

    if _preflight_offer_skip "$before"; then
        return 0
    fi

    started=$( date +%s )

    printf "  Running pre-release checks..."

    local output status
    output=$("$pm" run preflight 2>&1)
    status=$?

    if [ "$status" -eq 0 ]; then
        printf " ✅\n"

        _preflight_record_pass "$before" "$started" || true

        return 0
    fi

    printf " ❌\n\n"
    echo "$output"
    echo ""
    echo "❌ Pre-release checks failed. Aborting release."

    return 1
}

# Check the production dependencies for fixable HIGH and CRITICAL advisories,
# the ones the release image scan fails on, before anything is tagged. Runs on
# every release, a dry run included, and is never skipped with the preflight
# checks: an advisory published today fails the same lockfile that passed
# yesterday. SSH_RELEASE_SKIP_AUDIT=1 skips it.
# Returns 0 when nothing needs fixing or the audit is skipped; 1 otherwise.
#
# @since  [NEXT_VERSION]
function run_dependency_audit() {
    if [ ! -f "package.json" ]; then
        return 0
    fi

    if [ "${SSH_RELEASE_SKIP_AUDIT:-}" = "1" ]; then
        echo "  Dependency audit skipped (SSH_RELEASE_SKIP_AUDIT=1)."

        return 0
    fi

    printf "  Checking production dependencies for advisories..."

    local output status
    output=$( node "$SCRIPT_DIR/audit-dependencies.js" 2>&1 )
    status=$?

    if [ "$status" -eq 0 ]; then
        printf " ✅\n"

        return 0
    fi

    printf " ❌\n\n"
    echo "$output"
    echo ""
    echo "❌ Dependency audit failed. Aborting release."

    return 1
}

function ssh_create_release() {
    local version_bump="$1"

    local PACKAGE_MANAGER CURRENT_VERSION CURRENT_BRANCH DEFAULT_BRANCH
    PACKAGE_MANAGER=$(get_package_manager_for_project)
    CURRENT_VERSION=$(get_package_json_version)
    CURRENT_BRANCH=$(get_current_branch)
    DEFAULT_BRANCH=$(get_default_branch)

    # --- Guards -------------------------------------------------------------
    if ! is_git_repo; then
        echo "❌ Error: not inside a git repository."

        _release_abort
    fi

    if [ ! -f "package.json" ]; then
        echo "❌ Error: no package.json found in $(pwd)."

        _release_abort
    fi

    if [ "$CURRENT_BRANCH" != "development" ] && [ "$CURRENT_BRANCH" != "hotfix" ]; then
        echo "❌ Error: releases can only be created from 'development' or 'hotfix'."
        echo "   Current branch: $CURRENT_BRANCH"

        _release_abort
    fi

    if ! changelog_check_next_version; then
        echo "❌ Error: the top CHANGELOG.md entry is not '## [NEXT_VERSION] - [UNRELEASED]'."
        echo "   Update CHANGELOG.md before releasing."

        _release_abort
    fi

    # --- Dependency audit --------------------------------------------------
    # Seconds long, so it runs before the preflight checks and fails first.
    run_dependency_audit || _release_abort

    # --- Pre-release checks ------------------------------------------------
    # Run the project's preflight script (tests/lint/build) with output captured
    # so the release stays quiet. Runs on a dry run too - a dry run should
    # exercise the same checks a real release would; only the git operations are
    # skipped.
    run_preflight || _release_abort

    # --- Keep the build tools current --------------------------------------
    # Pull the latest @secret-santa-hat/build-tools before releasing; a real
    # update records a TSK changelog entry and is committed + pushed on its own.
    # This run continues on the already-loaded version - the upgrade applies from
    # the next release. Never let a self-update issue abort the release.
    if [ "${DRY_RUN:-false}" = "true" ]; then
        node "$SCRIPT_DIR/ssh-update.js" --dry-run 2>/dev/null || true
    else
        node "$SCRIPT_DIR/ssh-update.js" || true
    fi

    # --- Determine the target version --------------------------------------
    local NEW_VERSION=""
    local do_bump="true"

    if [ -n "$version_bump" ]; then
        NEW_VERSION=$(calculate_new_version "$CURRENT_VERSION" "$version_bump")
    else
        echo ""
        printf "  🔢 Version selection required (current: %s)\n" "$CURRENT_VERSION"

        local options=(
            "patch - Bug fixes (${CURRENT_VERSION} -> $(calculate_new_version "$CURRENT_VERSION" "patch"))"
            "minor - New features (${CURRENT_VERSION} -> $(calculate_new_version "$CURRENT_VERSION" "minor"))"
            "major - Breaking changes (${CURRENT_VERSION} -> $(calculate_new_version "$CURRENT_VERSION" "major"))"
            "hotfix - Critical fixes (${CURRENT_VERSION} -> $(calculate_new_version "$CURRENT_VERSION" "hotfix"))"
            "custom - Enter a custom version"
            "stay - Stay at current version (${CURRENT_VERSION})"
        )

        local selected
        selected=$(interactive_menu_select "Choose the version for this release:" "${options[@]}")

        if [ -z "$selected" ]; then
            echo "❌ Version selection cancelled. Aborting release."

            _release_abort
        fi

        local action
        action=$(echo "$selected" | cut -d' ' -f1)
        printf "  ✅ Selected: %s\n" "$selected"

        case "$action" in
            stay)
                do_bump="false"
                NEW_VERSION="$CURRENT_VERSION"
                ;;
            custom)
                read -r -e -p "Enter custom version: " -i "$CURRENT_VERSION" NEW_VERSION
                if [ -z "$NEW_VERSION" ]; then
                    echo "❌ No version supplied. Aborting release."

                    _release_abort
                fi
                ;;
            *)
                NEW_VERSION=$(calculate_new_version "$CURRENT_VERSION" "$action")
                ;;
        esac
    fi

    # --- Dry run: report the plan and stop ---------------------------------
    if [ "${DRY_RUN:-false}" = "true" ]; then
        echo ""
        echo "🧪 Dry run - no changes will be made."
        echo "    - Package manager:  $PACKAGE_MANAGER"
        echo "    - Current branch:   $CURRENT_BRANCH"
        echo "    - Default branch:   $DEFAULT_BRANCH"
        echo "    - Current version:  $CURRENT_VERSION"

        if [ "$do_bump" = "true" ]; then
            echo "    - Target version:   $NEW_VERSION"
        else
            echo "    - Target version:   $CURRENT_VERSION (staying)"
        fi

        echo ""
        echo "  Would then: bump versions, replace [NEXT_VERSION] placeholders, commit,"
        echo "  finalize the changelog, push, create release/$NEW_VERSION, tag v$NEW_VERSION,"
        echo "  publish a GitHub release, merge into $DEFAULT_BRANCH, and re-seed the changelog."
        echo ""
        echo "  ✅ Dry run complete."

        return 0
    fi

    # --- Apply the version bump --------------------------------------------
    if [ "$do_bump" = "true" ]; then
        set_json_version "package.json" "$NEW_VERSION"
        echo "    - Updated package.json."

        if [ -f "public/manifest.json" ]; then
            set_json_version "public/manifest.json" "$NEW_VERSION"
            echo "    - Updated public/manifest.json."
        fi

        # Bump the service worker APP_VERSION in place, like package.json.
        if [ -f "public/sw.js" ]; then
            sed_inplace "s/const APP_VERSION *= *'[^']*'/const APP_VERSION = '$NEW_VERSION'/g" public/sw.js
            echo "    - Updated public/sw.js APP_VERSION."
        fi

        replace_next_version_placeholders "$NEW_VERSION"

        git add . >/dev/null 2>&1
        git commit -m "Version $NEW_VERSION bump." >/dev/null 2>&1
        echo "    - Committed version bump."
    fi

    # Refresh version in case it changed.
    CURRENT_VERSION=$(get_package_json_version)

    # --- Finalize the changelog for this version ---------------------------
    changelog_update_current_version "$CURRENT_VERSION"
    echo "    - Finalized changelog for v$CURRENT_VERSION."

    # --- Push, branch, tag -------------------------------------------------
    git push -q >/dev/null 2>&1

    git checkout -b "release/$CURRENT_VERSION" >/dev/null 2>&1
    git push -q --set-upstream origin "release/$CURRENT_VERSION" >/dev/null 2>&1
    echo "    - Release branch created."

    git tag -a "v$CURRENT_VERSION" -m "Version $CURRENT_VERSION" >/dev/null 2>&1
    git push -q -u origin "v$CURRENT_VERSION" >/dev/null 2>&1
    echo "    - Tagged v$CURRENT_VERSION."

    # --- GitHub release ----------------------------------------------------
    if ! github_create_release "$CURRENT_VERSION"; then
        local notes_file
        notes_file=$( mktemp )
        extract_version_updates_from_changelog "$CURRENT_VERSION" > "$notes_file" 2>/dev/null || true

        echo "" >&2
        echo "❌ Error: GitHub release v$CURRENT_VERSION could not be created or confirmed." >&2
        echo "   release/$CURRENT_VERSION and tag v$CURRENT_VERSION were pushed, but the merge into" >&2
        echo "   '$DEFAULT_BRANCH' was not done, and the current branch is release/$CURRENT_VERSION." >&2
        echo "   Do not commit here. Check whether GitHub has the release:" >&2
        echo "     gh release view v$CURRENT_VERSION" >&2
        echo "   Only if it says \"release not found\", create it:" >&2
        echo "     gh release create v$CURRENT_VERSION -t v$CURRENT_VERSION -F $notes_file" >&2
        echo "   Then finish the release with:" >&2
        echo "     git checkout $DEFAULT_BRANCH" >&2
        echo "     git pull --ff-only" >&2
        echo "     git merge release/$CURRENT_VERSION --no-ff -m \"Merge release/$CURRENT_VERSION into $DEFAULT_BRANCH\"" >&2
        echo "     git push origin $DEFAULT_BRANCH" >&2
        echo "     git checkout $CURRENT_BRANCH" >&2
        echo "   and re-seed the changelog." >&2

        _release_abort
    fi

    if ! github_release_add_compare_link "$CURRENT_VERSION"; then
        echo "⚠️  Warning: failed to add compare link to the release." >&2
    fi

    echo "    - GitHub release created."

    # --- Merge into the default branch -------------------------------------
    # Report what git said rather than discarding it. Everything above is
    # already published - the release branch, the tag and the GitHub release -
    # so a checkout that fails here for a reason that has nothing to do with the
    # release (an index lock an editor is holding, a file a running dev server
    # has open) strands it half-finished and leaves the shell sitting on the
    # release branch, which is where the next commit then lands by mistake.
    local checkout_output
    if ! checkout_output=$(git checkout "$DEFAULT_BRANCH" 2>&1); then
        echo "" >&2
        echo "❌ Error: could not switch to '$DEFAULT_BRANCH'." >&2
        printf '   %s\n' "$checkout_output" >&2
        echo "   release/$CURRENT_VERSION, tag v$CURRENT_VERSION, and the GitHub release were created," >&2
        echo "   but the merge into '$DEFAULT_BRANCH' was not, and you are still on release/$CURRENT_VERSION." >&2
        echo "   Do not commit here. Once the problem is cleared, finish the release with:" >&2
        echo "     git checkout $DEFAULT_BRANCH" >&2
        echo "     git merge release/$CURRENT_VERSION --no-ff -m \"Merge release/$CURRENT_VERSION into $DEFAULT_BRANCH\"" >&2
        echo "     git push origin $DEFAULT_BRANCH" >&2

        _release_abort
    fi

    # Sync the default branch with its remote before merging the release into
    # it. Commits can land on the default branch directly on the remote - most
    # often Dependabot pull requests merged from the GitHub UI - which leaves the
    # local branch stale. Merging the release onto a stale base and pushing is
    # then rejected as a non-fast-forward; because the tag and GitHub release are
    # already published above, the release would abort half-finished and strand
    # the working branch on the default branch. Fast-forward to the remote first
    # so the later push is clean, and if any step fails, stop with a clear,
    # actionable message rather than a silent, half-applied release.
    git fetch -q origin "$DEFAULT_BRANCH" >/dev/null 2>&1 || true

    if git show-ref --verify --quiet "refs/remotes/origin/$DEFAULT_BRANCH"; then
        if ! git merge --ff-only "origin/$DEFAULT_BRANCH" >/dev/null 2>&1; then
            echo "" >&2
            echo "❌ Error: local '$DEFAULT_BRANCH' cannot be fast-forwarded to 'origin/$DEFAULT_BRANCH'." >&2
            echo "   It has commits the remote does not - a previous release may have failed to push." >&2
            echo "   release/$CURRENT_VERSION, tag v$CURRENT_VERSION, and the GitHub release were created," >&2
            echo "   but the merge into '$DEFAULT_BRANCH' was not. Reconcile '$DEFAULT_BRANCH' with the" >&2
            echo "   remote, merge 'release/$CURRENT_VERSION' into it, push, then re-seed the changelog." >&2

            _release_abort
        fi
    fi

    _release_clear_identical_untracked "release/$CURRENT_VERSION"

    local merge_output
    if ! merge_output=$(git merge "release/$CURRENT_VERSION" --no-ff -m "Merge release/$CURRENT_VERSION into $DEFAULT_BRANCH" 2>&1); then
        echo "" >&2

        if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
            echo "❌ Error: merging 'release/$CURRENT_VERSION' into '$DEFAULT_BRANCH' hit conflicts." >&2
            printf '   %s\n' "$merge_output" >&2
            echo "   Commits pulled from the remote (for example Dependabot bumps) touch the same files" >&2
            echo "   as this release. Resolve the conflicts, complete the merge, and push '$DEFAULT_BRANCH'." >&2
        else
            echo "❌ Error: git refused to merge 'release/$CURRENT_VERSION' into '$DEFAULT_BRANCH'." >&2
            printf '   %s\n' "$merge_output" >&2
            echo "   No merge was started and nothing conflicted. Clear the problem git names above," >&2
            echo "   then finish the release with:" >&2
            echo "     git merge release/$CURRENT_VERSION --no-ff -m \"Merge release/$CURRENT_VERSION into $DEFAULT_BRANCH\"" >&2
            echo "     git push origin $DEFAULT_BRANCH" >&2
        fi

        _release_abort
    fi

    local push_output
    if ! push_output=$(git push origin "$DEFAULT_BRANCH" 2>&1); then
        echo "" >&2
        echo "❌ Error: pushing '$DEFAULT_BRANCH' to origin failed." >&2
        printf '   %s\n' "$push_output" >&2
        echo "   The merge is committed locally; resolve the problem and push '$DEFAULT_BRANCH' manually." >&2

        _release_abort
    fi

    echo "    - Merged release/$CURRENT_VERSION into $DEFAULT_BRANCH."

    # --- Return to the working branch ---------------------------------------
    # This runs before the re-seed so that nothing the re-seed does can leave
    # the repository on "$DEFAULT_BRANCH". The checkout is tried again because
    # an editor's git integration reacts to the merge and push above and can
    # briefly hold `.git/index.lock`.
    local return_output=""
    local returned="false"
    local attempt

    for attempt in 1 2 3 4 5; do
        if return_output=$(git checkout "$CURRENT_BRANCH" 2>&1); then
            returned="true"

            break
        fi

        sleep 2
    done

    # --- Re-seed for the next cycle ----------------------------------------
    # The changelog template is left uncommitted on the working branch,
    # matching the gcrq end state. The service worker APP_VERSION is bumped in
    # place at release time (above), so there is no [NEXT_VERSION] template to
    # reset here.
    changelog_add_next_version_template --quiet

    if [ "$returned" != "true" ]; then
        echo "" >&2
        echo "❌ Error: v$CURRENT_VERSION was released, but returning to '$CURRENT_BRANCH' failed after 5 tries." >&2
        printf '   %s\n' "$return_output" >&2
        echo "   The repository is still on '$DEFAULT_BRANCH' with the re-seeded changelog. Run:" >&2
        echo "     git checkout $CURRENT_BRANCH" >&2

        _release_abort
    fi

    echo ""
    echo "  ✅ Release v$CURRENT_VERSION created."
}
