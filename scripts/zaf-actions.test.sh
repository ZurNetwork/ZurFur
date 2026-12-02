#!/bin/sh
# Tests for the zaf step actions in .zaf/actions: `push`'s ancestry check
# (a rewritten pushed commit is refused; a forward commit and a base merge
# push), and the task-branch check of `commit`, `push`, `pr-open`,
# `workspace-open`, `workspace-drop` and `merge-base` (main and the integration
# branch are refused before anything runs), `merge-base --probe` (it answers
# and keeps nothing), `slice-pr`'s net-change check and `workspace-drop`'s
# symbolic-link check. The push fixtures
# use a scratch jj repo and a local bare origin, never the real one, and a
# copy of `push` whose build slot is a stub, so a gate that already holds a
# slot never waits on another. Run directly, or via `just scripts-test`.
# Without jj (CI's `hooks` job) the push fixtures print a skip line.
set -eu

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
actions="$repo_root/.zaf/actions"
failures=0

ok() { echo "ok   $1"; }
fail() {
    echo "FAIL $1: $2"
    failures=$((failures + 1))
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A gh and a zaf that always fail come first on PATH, so no action under test
# can reach the real repository, through gh or through `zaf forge`.
mkdir -p "$tmp/bin"
printf '#!/bin/sh\necho "gh stub: $*" >&2\nexit 1\n' >"$tmp/bin/gh"
printf '#!/bin/sh\necho "zaf stub: $*" >&2\nexit 1\n' >"$tmp/bin/zaf"
chmod +x "$tmp/bin/gh" "$tmp/bin/zaf"
PATH="$tmp/bin:$PATH"
export PATH

# expect <name> <want exit> <text the output must hold> <action> <args...>:
# runs the action from $actions with ZAF_ROOT set to the scratch root.
expect() {
    name="$1" want="$2" text="$3" action="$4"
    shift 4
    got=0
    out="$(ZAF_ROOT="$tmp/root" sh "$actions/$action" "$@" 2>&1)" || got=$?
    if [ "$got" != "$want" ]; then
        fail "$name" "exit $got, wanted $want: $out"
        return
    fi
    case $out in
        *"$text"*) ok "$name" ;;
        *) fail "$name" "output lacks \"$text\": $out" ;;
    esac
}

# The task-branch check: main and the integration branch are not slices, and
# neither is the base the run names.
mkdir -p "$tmp/root"
export ZAF_VERSION=0.3
for branch in main feature/release-0.3; do
    expect "push refuses $branch" 1 "is not a task branch" push "$branch"
    expect "commit refuses $branch" 1 "is not a task branch" commit "$branch" message
    expect "pr-open refuses $branch" 1 "is not a task branch" pr-open "$branch" main title body
done
expect "workspace-open refuses main" 1 "is not a task branch" workspace-open main feature/release-0.3
expect "workspace-drop refuses the integration branch" 1 "is not a task branch" workspace-drop feature/release-0.3
expect "merge-base refuses main" 2 "is not a task branch" merge-base main feature/release-0.3
expect "pr-open refuses its own base" 1 "is the base" pr-open feature/release-0-3-1 feature/release-0-3-1 title body
export ZAF_BASE=feature/release-0.3
expect "pr-open refuses a slice of another release" 1 "is not a task branch of release 0.3" pr-open feature/release-0.4-1-2 feature/release-0.3 title body
expect "pr-open refuses a base other than ZAF_BASE" 1 "is not ZAF_BASE" pr-open feature/release-0.3-1-2 main title body
expect "pr-open reaches only the stub zaf" 2 "zaf stub: forge open -- feature/release-0.3-1-2 feature/release-0.3 [release-0.3] title" pr-open feature/release-0.3-1-2 feature/release-0.3 title body
expect "pr-merge reads only through the stub gh" 2 "gh stub: pr view 7" pr-merge 7
expect "merge-base refuses an option it does not know" 2 "usage: merge-base <slice> <base> [--keep | --probe]" merge-base feature/release-0.3-1-2 feature/release-0.3 --force
expect "commit refuses an option it does not know" 1 "usage: commit <slice> <message> [--empty]" commit feature/release-0.3-1-2 message --all
export ZAF_BASE=feature/release-0-3-1
expect "push refuses the base" 1 "is the base" push feature/release-0-3-1
expect "commit refuses the base" 1 "is the base" commit feature/release-0-3-1 message
unset ZAF_BASE ZAF_VERSION

# workspace-drop removes nothing through a symbolic link in the slice's path;
# the check comes before any jj call, so it runs where jj is missing too.
linked=feature/release-0.3-1-5
mkdir -p "$tmp/target/.jj" "$tmp/root/.zaf/workspaces/feature"
ln -s "$tmp/target" "$tmp/root/.zaf/workspaces/$linked"
expect "workspace-drop refuses a symbolic link" 1 "is a symbolic link" workspace-drop "$linked"
[ -d "$tmp/target/.jj" ] && ok "the link's target stays" || fail "the link's target stays" "$tmp/target is gone"

if ! command -v jj >/dev/null 2>&1; then
    echo "skip (no jj): the push fixtures"
    [ "$failures" -eq 0 ] || exit 1
    exit 0
fi

# The fixtures run copies of the actions, `push`'s with a build slot that is a
# stub running its command at once: the real slot would wait on the slot the
# gate running this test already holds.
slot_line='slot=/home/zuri/.cache/zurfur-locks/build-slot.sh'
mkdir -p "$tmp/actions"
cp "$actions"/* "$tmp/actions/"
printf '#!/bin/sh\nexec "$@"\n' >"$tmp/slot"
chmod +x "$tmp/slot"
awk -v from="$slot_line" -v to="slot=$tmp/slot" '$0 == from { print to; found = 1; next } { print } END { exit !found }' \
    "$actions/push" >"$tmp/actions/push" || {
    fail "push's copy" "push has no line $slot_line to point at the stub"
    exit 1
}
actions="$tmp/actions"

# One scratch repo, isolated as scripts/jj-push.test.sh isolates it. The root
# commits the two scripts push runs from the root (no .rs/.toml, so the cargo
# gate skips itself) and ignores .zaf/, where the slice's workspace lives.
printf '[user]\nname = "fixture"\nemail = "fixture@example.invalid"\n' >"$tmp/config.toml"
export JJ_CONFIG="$tmp/config.toml" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
root="$tmp/root"
origin="$tmp/origin.git"
slice=feature/release-0.3-1-2
dir="$root/.zaf/workspaces/$slice"
git init -q --bare "$origin"
jj git init "$root" >/dev/null 2>&1
(
    cd "$root"
    jj git remote add origin "$origin"
    mkdir scripts
    cp "$script_dir/jj-push.sh" "$script_dir/private-papers-check.sh" scripts/
    echo .zaf/ >.gitignore
    jj commit -m "base" >/dev/null 2>&1
    jj bookmark create base -r @- >/dev/null 2>&1
    mkdir -p "$(dirname "$dir")"
    jj workspace add --name "$slice" -r base "$dir" >/dev/null 2>&1
)

# in_slice <message>: commit a change in the slice's workspace.
in_slice() {
    (cd "$dir" && echo "$1" >>work.txt && jj commit -m "$1" >/dev/null 2>&1)
}
# on_origin: the slice's commit on origin, or nothing.
on_origin() {
    git --git-dir="$origin" rev-parse --verify -q "refs/heads/$slice" || true
}
# slice_head: the slice workspace's latest commit.
slice_head() {
    (cd "$dir" && jj log --no-graph -r @- -T commit_id)
}

in_slice "first"
expect "push sends a first push" 0 "" push "$slice"
[ "$(on_origin)" = "$(slice_head)" ] && ok "origin holds the first push" || fail "origin holds the first push" "origin at $(on_origin)"

in_slice "second"
expect "push passes a forward commit" 0 "" push "$slice"
[ "$(on_origin)" = "$(slice_head)" ] && ok "origin holds the forward commit" || fail "origin holds the forward commit" "origin at $(on_origin)"

# A base merge: the base moves on in the root, and the slice merges it in.
(cd "$root" && jj new base -m "base moves" >/dev/null 2>&1 && echo b >base.txt && jj commit -m "base moves" >/dev/null 2>&1 && jj bookmark set base -r @- >/dev/null 2>&1)
(cd "$dir" && jj new @- base -m "merge base" >/dev/null 2>&1 && jj new >/dev/null 2>&1)
expect "push passes a base merge" 0 "" push "$slice"
[ "$(on_origin)" = "$(slice_head)" ] && ok "origin holds the base merge" || fail "origin holds the base merge" "origin at $(on_origin)"

# A rewritten pushed commit: origin's bookmark is no longer an ancestor.
before="$(on_origin)"
(cd "$dir" && jj describe -r @- -m "merge base, rewritten" >/dev/null 2>&1)
expect "push refuses a rewritten pushed commit" 1 "rewrote a pushed commit" push "$slice"
[ "$(on_origin)" = "$before" ] && ok "origin keeps the pushed commit" || fail "origin keeps the pushed commit" "origin moved to $(on_origin)"

# workspace-open hands back a directory only when jj holds it under the
# slice's name: not when jj holds the slice elsewhere and another workspace
# sits at its directory, and not when another workspace alone sits there.
expect "workspace-open hands back the slice's own workspace" 0 "$dir" workspace-open "$slice" base
moved=feature/release-0.3-1-3
taken=feature/release-0.3-1-4
(
    cd "$root"
    jj workspace add --name "$moved" -r base "$tmp/elsewhere" >/dev/null 2>&1
    jj workspace add --name other -r base "$root/.zaf/workspaces/$moved" >/dev/null 2>&1
    jj workspace add --name another -r base "$root/.zaf/workspaces/$taken" >/dev/null 2>&1
)
expect "workspace-open refuses a slice jj holds elsewhere" 1 "jj holds workspace $moved at $tmp/elsewhere" workspace-open "$moved" base
expect "workspace-open refuses another workspace at the slice's directory" 1 "is jj workspace another, not $taken" workspace-open "$taken" base

# merge-base --probe answers and keeps nothing: a base that merges cleanly is
# quiet, one that conflicts names the paths, and the slice's head stays put.
(cd "$root" && jj new base -m "base moves again" >/dev/null 2>&1 && echo c >base2.txt && jj commit -m "base moves again" >/dev/null 2>&1 && jj bookmark set base -r @- >/dev/null 2>&1)
before="$(slice_head)"
expect "merge-base --probe passes a clean merge" 0 "" merge-base "$slice" base --probe
[ "$(slice_head)" = "$before" ] && ok "a clean probe leaves the slice's head" || fail "a clean probe leaves the slice's head" "head at $(slice_head)"
(cd "$root" && jj new base -m "base conflicts" >/dev/null 2>&1 && echo theirs >work.txt && jj commit -m "base conflicts" >/dev/null 2>&1 && jj bookmark set base -r @- >/dev/null 2>&1)
expect "merge-base --probe names a conflict" 1 "work.txt" merge-base "$slice" base --probe
[ "$(slice_head)" = "$before" ] && ok "a conflicted probe leaves the slice's head" || fail "a conflicted probe leaves the slice's head" "head at $(slice_head)"

# slice-pr publishes only a net change against the base: a commit a later one
# undoes is none, and a real change reaches `push` (the stub zaf, which fails).
undone=feature/release-0.3-1-6
undone_dir="$root/.zaf/workspaces/$undone"
printf '[board]\nrepo = "example/board"\n' >"$root/.zaf.toml"
(cd "$root" && jj workspace add --name "$undone" -r base "$undone_dir" >/dev/null 2>&1)
(cd "$undone_dir" && echo x >undone.txt && jj commit -m "add" >/dev/null 2>&1 && rm undone.txt && jj commit -m "undo" >/dev/null 2>&1)
slice_pr() {
    name="$1" want="$2" text="$3"
    ZAF_SLICE="$undone" ZAF_BASE=base ZAF_TASK_TITLE=title expect "$name" "$want" "$text" slice-pr 7
}
slice_pr "slice-pr refuses a slice whose commits undo each other" 1 "has no change against base"
ZAF_SLICE=../.. ZAF_BASE=base ZAF_TASK_TITLE=title expect "slice-pr refuses a slice name that leaves the workspaces directory" 1 "is not a relative path" slice-pr 7
(cd "$undone_dir" && echo y >kept.txt && jj commit -m "keep" >/dev/null 2>&1)
slice_pr "slice-pr takes a real change on to push" 1 "zaf stub: do push $undone"

# merge-base --keep twice before a commit merges the base once: the first base
# is no third parent when the base has moved again.
twice=feature/release-0.3-1-8
twice_dir="$root/.zaf/workspaces/$twice"
(cd "$root" && jj bookmark create base2 -r base >/dev/null 2>&1 && jj workspace add --name "$twice" -r base2 "$twice_dir" >/dev/null 2>&1)
(cd "$twice_dir" && echo own >own.txt && jj commit -m "own" >/dev/null 2>&1 && jj bookmark create "$twice" -r @- >/dev/null 2>&1 && echo more >more.txt)
for step in one two; do
    (cd "$root" && jj new base2 -m "base2 $step" >/dev/null 2>&1 && echo "$step" >"base2-$step.txt" && jj commit -m "base2 $step" >/dev/null 2>&1 && jj bookmark set base2 -r @- >/dev/null 2>&1)
    expect "merge-base --keep merges base move $step" 0 "merged base2 into $twice cleanly" merge-base "$twice" base2 --keep
done
parents="$(cd "$twice_dir" && jj log --no-graph -r 'parents(@)' -T '"x"')"
[ "$parents" = "xx" ] && ok "two --keep merges leave two parents" || fail "two --keep merges leave two parents" "parents: $parents"

[ "$failures" -eq 0 ] || exit 1
