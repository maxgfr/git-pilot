# shellcheck shell=bash
# Sourced by test-git-pilot.sh, which defines the helpers and the shared state.

section "branch-context"

bc=$(new_repo branch)
git -C "$bc" checkout -q -b feature
printf '%s\n' "feature" > "$bc/feature.txt"
git -C "$bc" add feature.txt
git -C "$bc" commit -q -m "feat: add feature file" -m "Explain why the feature exists."
mkdir -p "$bc/.github"
printf '%s\n' "## Summary" "## Testing" > "$bc/.github/pull_request_template.md"
git -C "$bc" add .github
git -C "$bc" commit -q -m "docs: add pull request template"
run "$bc" branch-context
assert_eq "branch-context succeeds" "$RC" "0"
assert_contains "branch-context detects the base" "$OUT" "Base: main"
assert_contains "branch-context lists commits" "$OUT" "feat: add feature file"
assert_contains "branch-context includes commit bodies" "$OUT" "Explain why the feature exists."
assert_contains "branch-context includes the PR template" "$OUT" "Pull request template (.github/pull_request_template.md)"
assert_contains "branch-context prints the diff" "$OUT" "+feature"
assert_contains "branch-context warns without upstream" "$ERR" "no upstream"

# Commit bodies larger than a pipe buffer used to kill the command (SIGPIPE, exit 141).
long=$(new_repo long-bodies)
git -C "$long" checkout -q -b feature
body=$(awk 'BEGIN { for (i = 0; i < 150; i++) print "body line " i " padded so that every commit carries about ten kilobytes" }')
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    git -C "$long" commit -q --allow-empty -m "feat: change $i" -m "$body"
done
run "$long" branch-context
assert_eq "branch-context survives long commit bodies" "$RC" "0"
assert_contains "branch-context says when commit bodies are cut" "$OUT" "more lines of commit bodies omitted"
assert_eq "branch-context caps commit bodies at 80 lines" "$(printf '%s\n' "$OUT" | grep -c '^  body line ')" "79"

mkdir -p "$bc/nested"
run "$bc/nested" branch-context
assert_contains "branch-context finds the PR template from a subdirectory" "$OUT" "Pull request template (.github/pull_request_template.md)"
run "$bc" branch-context --base feature
assert_eq "branch-context with no commits exits 1" "$RC" "1"
run "$bc" branch-context --base nope
assert_eq "branch-context with an unknown base exits 1" "$RC" "1"

section "branch-context reads no template outside the branch"

linked=$(new_repo linked-template)
printf '%s\n' "PASSWORD=outside-value" > "$TEST_DIR/outside.md"
mkdir -p "$TEST_DIR/outside-dir" "$linked/docs"
printf '%s\n' "PASSWORD=outside-value" > "$TEST_DIR/outside-dir/pull_request_template.md"
printf '%s\n' ".env" "private.md" > "$linked/.gitignore"
printf '%s\n' "PASSWORD=ignored-value" > "$linked/.env"
printf '%s\n' "PASSWORD=ignored-value" > "$linked/private.md"
printf '%s\n' "## Shared template" > "$linked/docs/shared.md"
git -C "$linked" switch -q -c topic
template_link() {
    rm -rf "$linked/.github" "$linked/PULL_REQUEST_TEMPLATE.md"
    [ "$1" = .github ] || mkdir -p "$linked/$(dirname "$1")"
    ln -s "$2" "$linked/$1"
    git -C "$linked" add -A
    git -C "$linked" commit -q -m "docs: template $1 $2"
    run "$linked" branch-context
}
template_link PULL_REQUEST_TEMPLATE.md .env
assert_eq "branch-context succeeds with an unsafe template" "$RC" "0"
assert_not_contains "a template that links to an ignored file is not read" "$OUT" "ignored-value"
assert_contains "it says so" "$OUT" "[... content omitted: "
template_link PULL_REQUEST_TEMPLATE.md private.md
assert_not_contains "whatever the name of the ignored file" "$OUT" "ignored-value"
template_link PULL_REQUEST_TEMPLATE.md "$TEST_DIR/outside.md"
assert_not_contains "nor one that links outside, by an absolute path" "$OUT" "outside-value"
template_link .github/pull_request_template.md ../../outside.md
assert_not_contains "nor by a relative one" "$OUT" "outside-value"
template_link .github "$TEST_DIR/outside-dir"
assert_not_contains "nor through a linked directory" "$OUT" "outside-value"
ln -s ../.env "$linked/docs/hop.md"
template_link PULL_REQUEST_TEMPLATE.md docs/hop.md
assert_not_contains "nor through two links" "$OUT" "ignored-value"
template_link .github/pull_request_template.md ../docs/shared.md
assert_contains "a link to a file of the branch is still followed" "$OUT" "## Shared template"
template_link .github docs
git -C "$linked" mv docs/shared.md docs/pull_request_template.md
git -C "$linked" commit -q -m "docs: rename"
run "$linked/docs" branch-context
assert_contains "and so is a linked directory, from a subdirectory" "$OUT" "## Shared template"
git -C "$linked" add -f .env
git -C "$linked" commit -q -m "chore: env"
template_link PULL_REQUEST_TEMPLATE.md .env
assert_not_contains "a tracked secret file is not a template" "$OUT" "ignored-value"
rm "$linked/docs/pull_request_template.md"
rm "$linked/PULL_REQUEST_TEMPLATE.md"
printf 'token: AKIA%s\n' "ABCDEFGHIJKLMNOP" > "$linked/PULL_REQUEST_TEMPLATE.md"
run "$linked" branch-context
assert_not_contains "a token in the template is not printed" "$OUT" "AKIAABCDEFGHIJKLMNOP"
