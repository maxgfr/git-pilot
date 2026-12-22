# shellcheck shell=bash
# Sourced by test-git-pilot.sh, which defines the helpers and the shared state.

section "rebase start / continue / abort"

remote="$TEST_DIR/remote.git"
git init -q --bare "$remote"
seed=$(new_repo seed)
printf '%s\n' "a" "b" "c" > "$seed/shared.txt"
git -C "$seed" add shared.txt
git -C "$seed" commit -q -m "feat: shared file"
git -C "$seed" remote add origin "$remote"
git -C "$seed" push -q -u origin main 2>/dev/null

local_clone="$TEST_DIR/local"
git clone -q "$remote" "$local_clone" 2>/dev/null

run "$local_clone" rebase start
assert_eq "rebase start without upstream changes succeeds" "$RC" "0"

printf '%s\n' "a" "upstream" "c" > "$seed/shared.txt"
git -C "$seed" commit -q -am "feat: upstream edit"
git -C "$seed" push -q 2>/dev/null

printf '%s\n' "a" "local" "c" > "$local_clone/shared.txt"
git -C "$local_clone" commit -q -am "feat: local edit"

run "$local_clone" push
assert_eq "rejected push exits 4" "$RC" "4"

run "$local_clone" rebase start
assert_eq "rebase start stops on conflicts (exit 3)" "$RC" "3"
assert_contains "rebase start names the conflicted file" "$ERR" "shared.txt"

run "$local_clone" merge-context
assert_contains "merge-context detects the rebase" "$OUT" "Rebase in progress"

run "$local_clone" rebase continue
assert_eq "rebase continue refuses unresolved conflicts (exit 3)" "$RC" "3"

run "$local_clone" rebase abort
assert_eq "rebase abort succeeds" "$RC" "0"
assert_eq "rebase abort restores the local commit" "$(git -C "$local_clone" log -1 --format=%s)" "feat: local edit"

run "$local_clone" rebase start
assert_eq "rebase start stops again (exit 3)" "$RC" "3"
printf '%s\n' "a" "upstream and local" "c" > "$local_clone/shared.txt"
run "$local_clone" mark-resolved shared.txt
run "$local_clone" rebase continue
assert_eq "rebase continue completes" "$RC" "0"
assert_eq "history is linear on top of upstream" "$(git -C "$local_clone" log --format=%s -2 | tr '\n' '|')" "feat: local edit|feat: upstream edit|"
assert_eq "rebased content is the resolution" "$(sed -n 2p "$local_clone/shared.txt")" "upstream and local"

run "$local_clone" push
assert_eq "push succeeds after rebase" "$RC" "0"

run "$local_clone" rebase continue
assert_eq "rebase continue without a rebase exits 1" "$RC" "1"

# A first push sets the upstream; exit 4 is kept for a remote that is ahead.
git -C "$local_clone" checkout -q -b topic
git -C "$local_clone" commit -q --allow-empty -m "feat: start topic"
run "$local_clone" push
assert_eq "push of a new branch succeeds" "$RC" "0"
assert_eq "push of a new branch sets its upstream" "$(git -C "$local_clone" rev-parse --abbrev-ref 'topic@{upstream}')" "origin/topic"
git -C "$local_clone" checkout -q main

run "$repo" push
assert_eq "push without any remote exits 1, not 4" "$RC" "1"
git -C "$local_clone" remote set-url --push origin "$TEST_DIR/no-such-remote.git"
git -C "$local_clone" commit -q --allow-empty -m "feat: unreachable"
run "$local_clone" push
assert_eq "push to an unreachable remote exits 1, not 4" "$RC" "1"
git -C "$local_clone" remote set-url --push origin "$remote"
git -C "$local_clone" reset -q --hard HEAD~1

# A branch whose remote branch was deleted goes back to its own remote, not origin.
fork="$TEST_DIR/fork.git"
git init -q --bare "$fork"
git -C "$local_clone" remote add fork "$fork"
git -C "$local_clone" checkout -q -b forked
git -C "$local_clone" commit -q --allow-empty -m "feat: forked work"
git -C "$local_clone" push -q -u fork forked 2>/dev/null
git -C "$local_clone" push -q fork --delete forked 2>/dev/null
git -C "$local_clone" fetch -q --prune fork
git -C "$local_clone" commit -q --allow-empty -m "feat: more forked work"
run "$local_clone" push
assert_eq "push of a branch whose remote branch is gone succeeds" "$RC" "0"
assert_eq "push keeps the branch's own remote" "$(git -C "$fork" rev-parse forked)" "$(git -C "$local_clone" rev-parse HEAD)"
assert_eq "push does not move the branch to origin" "$(git -C "$remote" rev-parse --verify --quiet refs/heads/forked || echo none)" "none"
assert_eq "push keeps the branch's upstream" "$(git -C "$local_clone" rev-parse --abbrev-ref 'forked@{upstream}')" "fork/forked"

# A first push to a branch that already exists remotely, and is ahead: exit 4,
# and the upstream is set so that 'rebase start' works right away.
git -C "$seed" fetch -q origin
git -C "$seed" checkout -q -b shared-topic origin/main
printf '%s\n' "upstream" > "$seed/upstream-topic.txt"
git -C "$seed" add upstream-topic.txt
git -C "$seed" commit -q -m "feat: upstream topic"
git -C "$seed" push -q origin shared-topic 2>/dev/null
git -C "$seed" checkout -q main
git -C "$local_clone" checkout -q -b shared-topic main
printf '%s\n' "local" > "$local_clone/local-topic.txt"
git -C "$local_clone" add local-topic.txt
git -C "$local_clone" commit -q -m "feat: local topic"
run "$local_clone" push
assert_eq "first push to a remote branch that is ahead exits 4" "$RC" "4"
assert_eq "a rejected first push still sets the upstream" "$(git -C "$local_clone" rev-parse --abbrev-ref 'shared-topic@{upstream}')" "origin/shared-topic"
run "$local_clone" rebase start
assert_eq "rebase start works after a rejected first push" "$RC" "0"
run "$local_clone" push
assert_eq "push succeeds after that rebase" "$RC" "0"

# A tag named like the new branch does not make the first push ambiguous.
git -C "$local_clone" checkout -q -b tagged main
git -C "$local_clone" tag tagged
git -C "$local_clone" commit -q --allow-empty -m "feat: tagged work"
run "$local_clone" push
assert_eq "first push of a branch named like a tag succeeds" "$RC" "0"
assert_eq "the branch, not the tag, was pushed" "$(git -C "$remote" rev-parse refs/heads/tagged)" "$(git -C "$local_clone" rev-parse HEAD)"
assert_eq "its upstream is set" "$(git -C "$local_clone" rev-parse --abbrev-ref 'tagged@{upstream}')" "origin/tagged"
git -C "$local_clone" checkout -q main

# In a single-branch clone, a rejected first push still sets up the rebase.
single="$TEST_DIR/single"
git clone -q --single-branch --branch main "$remote" "$single" 2>/dev/null
git -C "$single" checkout -q -b shared-topic
printf '%s\n' "single" > "$single/single-topic.txt"
git -C "$single" add single-topic.txt
git -C "$single" commit -q -m "feat: single topic"
run "$single" push
assert_eq "rejected first push in a single-branch clone exits 4" "$RC" "4"
assert_contains "the branch is added to what the single-branch clone fetches" "$(git -C "$single" config --get-all remote.origin.fetch)" "refs/heads/shared-topic"
run "$single" rebase start
assert_eq "rebase start works in that single-branch clone" "$RC" "0"
run "$single" push
assert_eq "push succeeds after that rebase" "$RC" "0"

# With push.default=matching, another branch that is behind changes nothing:
# only the current one is pushed.
git -C "$single" checkout -q main
git -C "$single" reset -q --hard HEAD~1 2>/dev/null || true
git -C "$single" commit -q --allow-empty -m "feat: diverged main"
git -C "$single" checkout -q shared-topic
git -C "$single" commit -q --allow-empty -m "feat: topic after rebase"
git -C "$single" config push.default matching
run "$single" push
assert_eq "another branch that is behind does not fail the push" "$RC" "0"
assert_eq "the current branch is pushed" "$(git -C "$remote" rev-parse refs/heads/shared-topic)" "$(git -C "$single" rev-parse HEAD)"

# A failing pre-push hook runs once, not twice.
git -C "$local_clone" commit -q --allow-empty -m "feat: hooked"
hooks="$TEST_DIR/hooks"
mkdir -p "$hooks"
printf '%s\n' '#!/bin/sh' "echo run >> \"$TEST_DIR/pre-push-runs\"" 'exit 1' > "$hooks/pre-push"
chmod +x "$hooks/pre-push"
git -C "$local_clone" config core.hooksPath "$hooks"
run "$local_clone" push
assert_eq "push refused by a hook exits 1, not 4" "$RC" "1"
assert_eq "the pre-push hook runs once" "$(wc -l < "$TEST_DIR/pre-push-runs" | xargs)" "1"
git -C "$local_clone" config push.default matching
run "$local_clone" push
assert_eq "with push.default=matching, a hook refusal still exits 1" "$RC" "1"
git -C "$local_clone" config --unset push.default
git -C "$local_clone" config --unset core.hooksPath
git -C "$local_clone" reset -q --hard HEAD~1
git -C "$local_clone" checkout -q main

# Arguments that would be ignored are refused instead.
printf '%s\n' "a" "second local edit" "c" > "$local_clone/shared.txt"
git -C "$local_clone" commit -q -am "feat: second local edit"
run "$local_clone" push --force
assert_eq "push refuses extra arguments" "$RC" "1"
assert_eq "a refused push sends nothing" "$(git -C "$local_clone" rev-list --count '@{upstream}..HEAD')" "1"
run "$local_clone" rebase start --autostash
assert_eq "rebase refuses extra arguments" "$RC" "1"
run "$local_clone" conflicts shared.txt
assert_eq "conflicts refuses arguments" "$RC" "1"
run "$local_clone" merge-context shared.txt
assert_eq "merge-context refuses arguments" "$RC" "1"

section "rebase with autostash and rerere"

# sync_upstream <line>: a new upstream commit that changes the shared line.
sync_upstream() {
    git -C "$seed" pull -q --rebase origin main 2>/dev/null
    printf '%s\n' "a" "$1" "c" > "$seed/shared.txt"
    git -C "$seed" commit -q -am "feat: upstream $1"
    git -C "$seed" push -q origin main 2>/dev/null
}
again="$TEST_DIR/again"
git clone -q "$remote" "$again" 2>/dev/null
git -C "$again" config rebase.autoStash true
sync_upstream "autostash"
printf '%s\n' "a" "uncommitted" "c" > "$again/shared.txt"
run "$again" rebase start
assert_eq "rebase start whose autostash conflicts exits 2" "$RC" "2"
assert_contains "it names the conflicted file" "$ERR" "  shared.txt"
assert_not_contains "it does not claim there are no conflicts" "$ERR" "no conflicts"
git -C "$again" reset -q --hard
git -C "$again" stash drop -q
git -C "$again" config --unset rebase.autoStash

git -C "$again" config rerere.enabled true
git -C "$again" config rerere.autoUpdate true
printf '%s\n' "a" "mine" "c" > "$again/shared.txt"
git -C "$again" commit -q -am "feat: mine"
mine=$(git -C "$again" rev-parse HEAD)
sync_upstream "rerere"
run "$again" rebase start
printf '%s\n' "a" "both" "c" > "$again/shared.txt"
run "$again" mark-resolved shared.txt
run "$again" rebase continue
assert_eq "the first resolution completes the rebase" "$RC" "0"
git -C "$again" reset -q --hard "$mine"
run "$again" rebase start
assert_eq "a conflict resolved by rerere still exits 3" "$RC" "3"
assert_contains "it says where the resolution comes from" "$ERR" "rerere"
run "$again" conflicts
assert_eq "it leaves nothing to resolve" "$OUT" ""
printf '%s\n' '#!/bin/sh' 'exit 1' > "$hooks/prepare-commit-msg"
chmod +x "$hooks/prepare-commit-msg"
git -C "$again" config core.hooksPath "$hooks"
run "$again" rebase continue
assert_eq "rebase continue refused by a hook exits 1, not 3" "$RC" "1"
git -C "$again" config --unset core.hooksPath
run "$again" rebase continue
assert_eq "rebase continue then completes" "$RC" "0"
assert_eq "with the recorded resolution" "$(sed -n 2p "$again/shared.txt")" "both"

section "push names the current branch only"

one_remote="$TEST_DIR/one-remote.git"
git init -q --bare "$one_remote"
one=$(new_repo one)
git -C "$one" remote add origin "$one_remote"
git -C "$one" push -q -u origin main 2>/dev/null
git -C "$one" branch other
git -C "$one" push -q -u origin other 2>/dev/null
git -C "$one" push -q origin main:refs/heads/remote-only 2>/dev/null
published=$(git -C "$one" rev-parse main)
remote_ref() { git -C "$1" rev-parse --verify --quiet "refs/heads/$2" || echo none; }
# A local branch with work that was not published, and a rewritten current branch.
git -C "$one" checkout -q other
git -C "$one" commit -q --allow-empty -m "feat: private work"
git -C "$one" checkout -q main
git -C "$one" commit -q --amend --allow-empty -m "chore: rewritten"

git -C "$one" config remote.origin.push "+refs/heads/main:refs/heads/main"
run "$one" push
assert_eq "a forced refspec in remote.*.push is not used (exit 4)" "$RC" "4"
assert_eq "the published commit stays" "$(remote_ref "$one_remote" main)" "$published"
git -C "$one" config remote.origin.push "+refs/heads/*:refs/heads/*"
run "$one" push
assert_eq "nor is a forced wildcard (exit 4)" "$RC" "4"
assert_eq "another branch is not published by it" "$(remote_ref "$one_remote" other)" "$published"
git -C "$one" config --unset remote.origin.push

git -C "$one" config remote.origin.mirror true
run "$one" push
assert_eq "a mirror remote is not forced either (exit 4)" "$RC" "4"
assert_eq "a mirror remote keeps the published commit" "$(remote_ref "$one_remote" main)" "$published"
git -C "$one" reset -q --hard "$published"
git -C "$one" commit -q --allow-empty -m "feat: on top"
run "$one" push
assert_eq "push to a mirror remote succeeds" "$RC" "0"
assert_eq "it sends the current branch" "$(remote_ref "$one_remote" main)" "$(git -C "$one" rev-parse main)"
assert_eq "it does not send the other branches" "$(remote_ref "$one_remote" other)" "$published"
assert_eq "it does not delete the branches that only the remote has" "$(remote_ref "$one_remote" remote-only)" "$published"
git -C "$one" config --unset remote.origin.mirror

for default in matching nothing simple upstream current; do
    git -C "$one" config push.default "$default"
    git -C "$one" commit -q --allow-empty -m "feat: with $default"
    run "$one" push
    assert_eq "push succeeds with push.default=$default" "$RC" "0"
    assert_eq "push.default=$default sends the current branch" "$(remote_ref "$one_remote" main)" "$(git -C "$one" rev-parse main)"
    assert_eq "push.default=$default does not publish another branch" "$(remote_ref "$one_remote" other)" "$published"
done
git -C "$one" config --unset push.default

# "git checkout -b topic origin/main" makes main the upstream of topic: as with
# Git's own default, the push does not land on main unless push.default says so.
git -C "$one" checkout -q -b topic origin/main
git -C "$one" commit -q --allow-empty -m "feat: topic"
main_before=$(remote_ref "$one_remote" main)
run "$one" push
assert_eq "an upstream with another name is refused (exit 1)" "$RC" "1"
assert_contains "the refusal names the upstream" "$ERR" "origin/main"
assert_eq "the upstream is left alone" "$(remote_ref "$one_remote" main)" "$main_before"
git -C "$one" config push.default current
run "$one" push
assert_eq "push.default=current sends it under its own name" "$(remote_ref "$one_remote" topic)" "$(git -C "$one" rev-parse topic)"
assert_eq "and leaves the upstream alone" "$(remote_ref "$one_remote" main)" "$main_before"
git -C "$one" config push.default upstream
run "$one" push
assert_eq "push.default=upstream sends it to its upstream" "$(remote_ref "$one_remote" main)" "$(git -C "$one" rev-parse topic)"
git -C "$one" config --unset push.default

git -C "$one" checkout -q -b stacked --track topic 2>/dev/null
run "$one" push
assert_eq "a local branch as the upstream is refused (exit 1)" "$RC" "1"
assert_contains "the refusal says what to run" "$ERR" "git push -u <remote> stacked"
git -C "$one" checkout -q topic

# With a push remote of its own, the branch goes there, under its own name.
one_fork="$TEST_DIR/one-fork.git"
git init -q --bare "$one_fork"
git -C "$one" remote add fork "$one_fork"
git -C "$one" config branch.topic.pushRemote fork
run "$one" push
assert_eq "push goes to branch.*.pushRemote" "$(remote_ref "$one_fork" topic)" "$(git -C "$one" rev-parse topic)"
assert_eq "only the current branch goes there" "$(git -C "$one_fork" for-each-ref --format='%(refname)')" "refs/heads/topic"
assert_eq "the upstream does not change" "$(git -C "$one" rev-parse --abbrev-ref 'topic@{upstream}')" "origin/main"

section "rebase stopped with nothing left to commit"

# The recorded resolution is our side as it is: nothing is staged after it.
ours_up=$(new_repo rerere-ours)
printf '%s\n' "a" "b" "c" > "$ours_up/f.txt"
git -C "$ours_up" add f.txt
git -C "$ours_up" commit -q -m "feat: base"
ours="$TEST_DIR/rerere-ours-clone"
git clone -q "$ours_up" "$ours" 2>/dev/null
git -C "$ours" config rerere.enabled true
git -C "$ours" config rerere.autoUpdate true
printf '%s\n' "a" "up" "c" > "$ours_up/f.txt"
printf '%s\n' "new" > "$ours_up/later.txt"
git -C "$ours_up" add -A
git -C "$ours_up" commit -q -m "feat: up"
printf '%s\n' "a" "mine" "c" > "$ours/f.txt"
git -C "$ours" commit -q -am "feat: mine"
mine=$(git -C "$ours" rev-parse HEAD)
run "$ours" rebase start
run "$ours" take ours f.txt
git -C "$ours" rerere
run "$ours" rebase continue
assert_eq "keeping our side completes the rebase" "$RC" "0"
git -C "$ours" reset -q --hard "$mine"
run "$ours" rebase start
assert_eq "a recorded resolution that keeps our side still exits 3" "$RC" "3"
assert_contains "it says where the resolution comes from" "$ERR" "rerere"
run "$ours" rebase continue
assert_eq "rebase continue then completes" "$RC" "0"

# A step that Git could not start, right after a resolved one, is an error.
git -C "$ours" reset -q --hard "$mine"
rm -rf "$ours/.git/rr-cache"
git -C "$ours" rm -q --cached f.txt
git -C "$ours" reset -q
printf '%s\n' "mine" > "$ours/blocked.txt"
git -C "$ours" add blocked.txt
git -C "$ours" commit -q -m "feat: blocked"
run "$ours" rebase start
assert_eq "the first commit stops on its conflict" "$RC" "3"
printf '%s\n' "a" "both" "c" > "$ours/f.txt"
run "$ours" mark-resolved f.txt
printf '%s\n' "untracked" > "$ours/blocked.txt"
run "$ours" rebase continue
assert_eq "a commit that an untracked file blocks exits 1, not 3" "$RC" "1"
rm "$ours/blocked.txt"
run "$ours" rebase abort
