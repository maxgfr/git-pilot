# shellcheck shell=bash
# Sourced by test-git-pilot.sh, which defines the helpers and the shared state.

section "staging guard"

guard=$(new_repo guard)
printf 'TOKEN=%s\n' "x" > "$guard/.env"
git -C "$guard" add .env
run "$guard" commit-context
assert_eq "commit-context still succeeds with flagged files" "$RC" "0"
assert_contains "commit-context flags secret files" "$OUT" "secret-file: .env"
run "$guard" commit -m "chore: add env"
assert_eq "commit refuses flagged files (exit 5)" "$RC" "5"
assert_eq "refused commit leaves HEAD unchanged" "$(git -C "$guard" log --format=%s -1)" "chore: initialize fixture"
run "$guard" commit -m "chore: add env" --allow-flagged
assert_eq "commit --allow-flagged proceeds" "$RC" "0"

printf 'aws_key = "AKIA%s"\n' "ABCDEFGHIJKLMNOP" > "$guard/config.py"
git -C "$guard" add config.py
run "$guard" commit-context
assert_contains "commit-context flags token-like content" "$OUT" "secret-content: config.py"
git -C "$guard" reset -q config.py

printf '%s\n' "API_KEY=" > "$guard/.env.example"
git -C "$guard" add .env.example
run "$guard" commit-context
assert_not_contains "example env files are not flagged" "$OUT" "Warnings"
git -C "$guard" reset -q .env.example

head -c 2048 /dev/zero > "$guard/blob.bin"
git -C "$guard" add blob.bin
run_env "$guard" GIT_PILOT_MAX_FILE_SIZE=1024 commit-context
assert_contains "commit-context flags large files" "$OUT" "large-file: blob.bin (2048 bytes)"

# An invalid size limit used to disable the large-file check silently.
run_env "$guard" GIT_PILOT_MAX_FILE_SIZE=1k commit -m "chore: add blob" --dry-run
assert_eq "an invalid size limit exits 1" "$RC" "1"
assert_contains "an invalid size limit is named" "$ERR" "GIT_PILOT_MAX_FILE_SIZE must be"

# Token patterns need a boundary: "sk-" also ends ordinary words (mask-, risk-, task-).
git -C "$guard" reset -q blob.bin
printf '%s\n' ".mask-image-linear-gradient-to-bottom-from-black-to-transparent { }" > "$guard/style.css"
printf '%s\n' "see risk-management-and-compliance-framework-overview-2024" >> "$guard/style.css"
git -C "$guard" add style.css
run "$guard" commit-context
assert_not_contains "kebab-case words are not flagged as API keys" "$OUT" "secret-content"
git -C "$guard" reset -q style.css

printf 'api_key = "sk-%s"\n' "abcdefghijklmnopqrstuvwxyz0123456789" > "$guard/keys.txt"
git -C "$guard" add keys.txt
run "$guard" commit-context
assert_contains "API keys are still flagged" "$OUT" "secret-content: keys.txt"
git -C "$guard" reset -q keys.txt

# An added line that starts with "++ " looks like a "+++ " file header in the diff.
printf '%s\n' "++ counter" > "$guard/notes.txt"
printf 'token = "AKIA%s"\n' "ABCDEFGHIJKLMNOP" >> "$guard/notes.txt"
git -C "$guard" add notes.txt
run "$guard" commit-context
assert_contains "flagged content is attributed to the right file" "$OUT" "secret-content: notes.txt"
git -C "$guard" config diff.noprefix true
run "$guard" commit-context
assert_contains "flagged paths survive diff.noprefix" "$OUT" "secret-content: notes.txt"

# Other well-known token formats. Each sample is assembled here from pieces, so
# that this file never contains anything shaped like a real token.
flagged_sample() {
    local name="$1" sample="$2"
    printf 'value = "%s"\n' "$sample" > "$guard/candidate.txt"
    git -C "$guard" add candidate.txt
    run "$guard" commit-context
    assert_contains "$name is flagged" "$OUT" "secret-content: candidate.txt"
    git -C "$guard" rm -q --cached candidate.txt
}
alnum="abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
hex="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
flagged_sample "a Stripe live key" "sk_""live_${alnum:0:24}"
flagged_sample "a GitLab token" "glpat""-${alnum:0:20}"
flagged_sample "an npm token" "npm""_${alnum:0:36}"
flagged_sample "a Hugging Face token" "hf""_${alnum:0:34}"
flagged_sample "a SendGrid key" "SG"".${alnum:0:22}.${alnum:0:43}"
flagged_sample "a PyPI token" "pypi""-AgEIcHlwaS5vcmc${alnum:0:50}"
flagged_sample "a DigitalOcean token" "dop""_v1_${hex}"
flagged_sample "a Slack webhook" "https://hooks.slack"".com/services/T${alnum:0:9}/B${alnum:0:9}/${alnum:0:24}"
rm "$guard/candidate.txt"

# gitleaks, when installed, flags formats that the built-in patterns do not know.
hex="8f3a9c2e7b1d4f6a0c5e9b3d7f2a6c1e"
printf 'shopify = "%s"\n' "shpat""_$hex" > "$guard/shop.txt"
git -C "$guard" add shop.txt
run_env "$guard" GIT_PILOT_GITLEAKS=0 commit-context
assert_not_contains "the built-in patterns do not know Shopify tokens" "$OUT" "secret-content: shop.txt"
if command -v gitleaks >/dev/null 2>&1; then
    run_env "$guard" GIT_PILOT_GITLEAKS=1 commit-context
    assert_contains "gitleaks flags a Shopify token" "$OUT" "secret-content: shop.txt"
    run_env "$guard" GIT_PILOT_GITLEAKS=1 commit -m "feat: shop" --dry-run
    assert_eq "commit refuses what gitleaks flags (exit 5)" "$RC" "5"
    assert_contains "commit names the file gitleaks flagged" "$ERR" "secret-content: shop.txt"
    printf 'aws_key = "AKIA%s"\n' "ABCDEFGHIJKLMNOP" > "$guard/both.txt"
    git -C "$guard" add both.txt
    run_env "$guard" GIT_PILOT_GITLEAKS=1 commit-context
    assert_eq "a file flagged by both checks is listed once" "$(printf '%s\n' "$OUT" | grep -c 'secret-content: both.txt')" "1"
    git -C "$guard" rm -q --cached both.txt
    # Paths come back from its JSON report decoded, and quoted the way Git does.
    printf 'shopify = "%s"\n' "shpat""_$hex" > "$guard/amp&er.txt"
    printf 'shopify = "%s"\n' "shpat""_$hex" > "$guard/ta"$'\t'"b.txt"
    git -C "$guard" add -A
    run_env "$guard" GIT_PILOT_GITLEAKS=1 commit-context
    assert_contains "gitleaks paths are decoded" "$OUT" "secret-content: amp&er.txt"
    assert_contains "gitleaks paths are quoted like Git does" "$OUT" 'secret-content: "ta\tb.txt"'
    git -C "$guard" rm -q --cached "amp&er.txt" "ta"$'\t'"b.txt"
    rm "$guard/amp&er.txt" "$guard/ta"$'\t'"b.txt"
else
    printf 'SKIP gitleaks is not installed: its integration was not tested\n'
fi

# A gitleaks that hangs is stopped, and one that fails is reported, once.
stub="$TEST_DIR/stub-bin"
mkdir -p "$stub"
printf '%s\n' '#!/bin/sh' "echo run >> \"$TEST_DIR/stub-runs\"" '[ "$2" = "--help" ] && exit 0' 'sleep 30' > "$stub/gitleaks"
chmod +x "$stub/gitleaks"
started=$(date +%s)
OUT=$(cd "$guard" && PATH="$stub:$PATH" GIT_PILOT_GITLEAKS=1 GIT_PILOT_GITLEAKS_TIMEOUT=2 "$GIT_PILOT" commit-context 2>"$TEST_DIR/stderr" </dev/null)
RC=$?
ERR=$(cat "$TEST_DIR/stderr")
elapsed=$(( $(date +%s) - started ))
assert_eq "a hanging gitleaks does not fail commit-context" "$RC" "0"
assert_contains "a hanging gitleaks is reported" "$ERR" "did not finish within 2s"
if [ "$elapsed" -lt 20 ]; then pass "a hanging gitleaks is stopped by the timeout"; else fail "a hanging gitleaks is stopped by the timeout (${elapsed}s)"; fi
# Its watcher leaves no sleep behind (an unusual timeout makes the process easy to find).
printf '%s\n' '#!/bin/sh' '[ "$2" = "--help" ] && exit 0' 'exit 0' > "$stub/gitleaks"
(cd "$guard" && PATH="$stub:$PATH" GIT_PILOT_GITLEAKS=1 GIT_PILOT_GITLEAKS_TIMEOUT=4321 "$GIT_PILOT" commit-context >/dev/null 2>&1 </dev/null)
if pgrep -f 'sleep 4321' >/dev/null; then fail "the gitleaks watcher leaves no sleep behind"; else pass "the gitleaks watcher leaves no sleep behind"; fi
printf '%s\n' '#!/bin/sh' "echo run >> \"$TEST_DIR/stub-fail-runs\"" '[ "$2" = "--help" ] && exit 0' 'exit 3' > "$stub/gitleaks"
(cd "$guard" && PATH="$stub:$PATH" GIT_PILOT_GITLEAKS=1 "$GIT_PILOT" commit -m "feat: shop" --dry-run >/dev/null 2>&1 </dev/null)
# One run to tell the version (--help), one scan: no second attempt.
assert_eq "a failing gitleaks scans once" "$(grep -c run "$TEST_DIR/stub-fail-runs")" "2"
git -C "$guard" rm -q --cached shop.txt

# A NUL byte in a text diff must not blind the token scan (GNU grep would call
# the whole stream binary), nor hide a token on the same line (macOS awk).
nul=$(new_repo nul-byte)
{ awk 'BEGIN { for (i = 0; i < 200; i++) print "padding line " i " to pass the first 8000 bytes of the diff" }'
  printf 'a\000b\n'; printf 'x\000 key = "AKIA%s"\n' "ABCDEFGHIJKLMNOP"; } > "$nul/data.txt"
printf 'aws_key = "AKIA%s"\n' "QRSTUVWXYZABCDEF" > "$nul/later.txt"
git -C "$nul" add -A
run "$nul" commit -m "feat: nul" --dry-run
assert_eq "commit refuses a key next to a NUL byte (exit 5)" "$RC" "5"
assert_contains "the key after the NUL on the same line is found" "$ERR" "secret-content: data.txt"
assert_contains "a key in a later file is still found" "$ERR" "secret-content: later.txt"

git -C "$guard" mv .env .env.production
run "$guard" commit-context
assert_contains "a renamed secret file is flagged under its new name" "$OUT" "secret-file: .env.production"

section "secrets are not printed for the model"

private=$(new_repo private)
printf '%s\n' "PASSWORD=hunter2" > "$private/.env"
printf '%s\n' "PASSWORD=hunter3" > "$private/q\"q.key"
printf '%s\n' "plain content" > "$private/notes.txt"
git -C "$private" add -A
git -C "$private" config diff.noprefix true
run "$private" commit-context
assert_contains "commit-context still warns about the secret" "$OUT" "secret-file: .env"
assert_not_contains "commit-context leaves its content out" "$OUT" "hunter2"
assert_not_contains "also under a quoted name" "$OUT" "hunter3"
assert_contains "commit-context says so" "$OUT" "content omitted: .env is named like a secret file"
assert_contains "commit-context keeps the other files" "$OUT" "+plain content"
run_env "$private" GIT_PILOT_AI_CMD='if grep -q hunter; then echo "fix: leaked"; else echo "fix: safe"; fi' fix --ai --allow-flagged --dry-run
assert_eq "quick --ai --allow-flagged does not send it either" "$OUT" "fix: safe"

pgp=$(new_repo pgp)
printf -- '-----BEGIN PGP PRIVATE KEY BLOCK-----\n\nabc\n' > "$pgp/export.asc"
git -C "$pgp" add export.asc
run "$pgp" commit -m "docs: key"
assert_eq "an exported PGP private key is refused (exit 5)" "$RC" "5"

section "secrets being removed are not printed either"

# A secret that a commit removes is often still valid, and its old value is in
# the diff. Leaving it out is not a warning: the commit is what should happen.
gone=$(new_repo secret-gone)
ghp="ghp""_${alnum:0:36}"
mkdir -p "$gone/my dir"
printf 'API_KEY=%s\n' "old-env-value" > "$gone/.env"
printf 'token = "%s"\nname = "app"\n' "$ghp" > "$gone/conf.py"
printf '%s\n' "a = 1" "token = \"$ghp\"" "b = 2" > "$gone/context.py"
printf '%s\n' "l1" "l2" "l3" "l4" "PASS=old-prod-value" "l6" > "$gone/.env.prod"
printf 'key = "%s"\n' "$ghp" > "$gone/my dir/old conf.txt"
printf '%s\n' "plain old" > "$gone/plain.txt"
git -C "$gone" add -A
git -C "$gone" commit -q -m "chore: secrets" --no-verify
git -C "$gone" branch -M main
git -C "$gone" switch -q -c cleanup
git -C "$gone" rm -q .env
printf 'token = os.environ["TOKEN"]\nname = "app"\n' > "$gone/conf.py"
printf '%s\n' "a = 1" "token = \"$ghp\"" "b = 3" > "$gone/context.py"
git -C "$gone" mv .env.prod settings.txt
printf '%s\n' "l1" "l2" "l3" "l4" "PASS=" "l6" > "$gone/settings.txt"
printf '%s\n' "key = none" > "$gone/my dir/old conf.txt"
printf '%s\n' "plain new" > "$gone/plain.txt"
git -C "$gone" add -A
git -C "$gone" config diff.renames false
for context in commit-context branch-context; do
    if [ "$context" = branch-context ]; then
        git -C "$gone" commit -q -m "fix: remove secrets" --no-verify
        git -C "$gone" config diff.noprefix true
    fi
    run "$gone" "$context"
    assert_eq "$context succeeds" "$RC" "0"
    assert_not_contains "$context leaves out a deleted secret file" "$OUT" "old-env-value"
    assert_not_contains "$context leaves out a file renamed from a secret name" "$OUT" "old-prod-value"
    assert_not_contains "$context leaves out a removed or unchanged token" "$OUT" "$ghp"
    assert_contains "$context says why for a secret file" "$OUT" "[... content omitted: .env is named like a secret file]"
    assert_contains "$context says why for a rename" "$OUT" "[... content omitted: .env.prod is named like a secret file]"
    assert_contains "$context says why for a removed token" "$OUT" "[... content omitted: a removed line looks like a secret]"
    assert_contains "$context says why for a context line" "$OUT" "[... content omitted: an unchanged line looks like a secret]"
    assert_contains "$context still names the file with a space" "$OUT" "diff --git a/my dir/old conf.txt b/my dir/old conf.txt"
    assert_eq "$context leaves out those five files only" "$(printf '%s\n' "$OUT" | grep -c 'content omitted')" "5"
    assert_contains "$context keeps the other files" "$OUT" "+plain new"
    assert_not_contains "$context does not warn about a removed secret" "$OUT$ERR" "Warnings"
    if [ "$context" = commit-context ]; then
        run_env "$gone" GIT_PILOT_AI_CMD='if grep -qE "old-|ghp""_"; then echo "fix: leaked"; else echo "fix: safe"; fi' fix --ai --dry-run
        assert_eq "--ai does not send a removed secret, nor ask for --allow-flagged" "$OUT" "fix: safe"
        run "$gone" commit -m "fix: remove secrets" --dry-run
        assert_eq "commit accepts the removal of secrets" "$RC" "0"
    fi
done

# Rewritten too much for Git to call it a rename: its lines still give it away.
split=$(new_repo secret-split)
printf '%s\n' "DB_PASSWORD=old-split-value" > "$split/.env"
git -C "$split" add -A
git -C "$split" commit -q -m "chore: env" --no-verify
git -C "$split" rm -q .env
{ awk 'BEGIN { for (i = 0; i < 30; i++) print "setting number " i }'; printf '%s\n' "DB_PASSWORD=old-split-value"; } > "$split/settings.txt"
printf '%s\n' "plain new" > "$split/plain.txt"
git -C "$split" add -A
run "$split" commit-context
assert_not_contains "a secret moved out of a secret file is left out" "$OUT" "old-split-value"
assert_contains "and the other files stay" "$OUT" "+plain new"

if command -v gitleaks >/dev/null 2>&1; then
    shpat="shpat""_$hex"
    leaks=$(new_repo secret-gone-gitleaks)
    printf 'shopify = "%s"\n' "$shpat" > "$leaks/shop conf.txt"
    printf '%s\n' "plain old" > "$leaks/plain.txt"
    git -C "$leaks" add -A
    git -C "$leaks" commit -q -m "chore: shop" --no-verify
    printf 'shopify = none\n' > "$leaks/shop conf.txt"
    printf '%s\n' "plain new" > "$leaks/plain.txt"
    git -C "$leaks" add -A
    run_env "$leaks" GIT_PILOT_GITLEAKS=1 commit-context
    assert_not_contains "what gitleaks knows is left out when removed too" "$OUT" "$shpat"
    assert_contains "with the reason" "$OUT" "[... content omitted: a removed line looks like a secret]"
    assert_contains "and the other files stay" "$OUT" "+plain new"
fi

section "secrets in a file that changed type"

typed=$(new_repo type-change)
ln -s elsewhere "$typed/.env"
ln -s elsewhere "$typed/conf.txt"
ln -s elsewhere "$typed/big.bin"
git -C "$typed" add -A
git -C "$typed" commit -q -m "chore: links"
rm "$typed/.env" "$typed/conf.txt" "$typed/big.bin"
printf '%s\n' "PASSWORD=only-a-test" > "$typed/.env"
printf 'aws_key = "AKIA%s"\n' "ABCDEFGHIJKLMNOP" > "$typed/conf.txt"
head -c 2048 /dev/zero > "$typed/big.bin"
git -C "$typed" add -A
run_env "$typed" GIT_PILOT_MAX_FILE_SIZE=1024 fix --no-push
assert_eq "a link replaced by a secret file is refused (exit 5)" "$RC" "5"
assert_contains "the secret file is named" "$ERR" "secret-file: .env"
assert_contains "and so is the one with a token" "$ERR" "secret-content: conf.txt"
assert_contains "and the large one" "$ERR" "large-file: big.bin (2048 bytes)"
assert_eq "nothing is committed" "$(git -C "$typed" log -1 --format=%s)" "chore: links"

section "secrets at the start of a line and under unusual names"

# The first character of a diff line is not part of the text: "-sk-..." is a
# removed "sk-...", not a word that ends in "-sk-".
bare=$(new_repo bare-token)
sk="sk""-00000000000000000000000000000000"
printf '%s\n' "$sk" > "$bare/token.txt"
printf '%s\n' "$sk" "old" > "$bare/unchanged.txt"
git -C "$bare" add -A
git -C "$bare" commit -q -m "chore: tokens" --no-verify
git -C "$bare" switch -q -c cleanup
git -C "$bare" rm -q token.txt
printf '%s\n' "$sk" "new" > "$bare/unchanged.txt"
git -C "$bare" add -A
run "$bare" commit-context
assert_eq "commit-context succeeds" "$RC" "0"
assert_not_contains "commit-context leaves out a token alone on its line" "$OUT" "$sk"
assert_contains "it says why for the removed one" "$OUT" "[... content omitted: a removed line looks like a secret]"
assert_contains "it says why for the unchanged one" "$OUT" "[... content omitted: an unchanged line looks like a secret]"
run_env "$bare" GIT_PILOT_AI_CMD='if grep -q "sk""-000"; then echo "fix: leaked"; else echo "fix: safe"; fi' fix --ai --dry-run
assert_eq "--ai does not send it" "$OUT" "fix: safe"
git -C "$bare" commit -q -m "fix: remove token" --no-verify
run "$bare" branch-context
assert_not_contains "branch-context leaves it out too" "$OUT" "$sk"

# Names that Git prints quoted, with a quote, a newline or a backslash inside.
odd=$(new_repo odd-secret-names)
printf '%s\n' "PASSWORD=quoted-value" > "$odd/.env.\"local\""
printf '%s\n' "PASSWORD=newline-value" > "$odd/.env.a"$'\n'"b"
printf '%s\n' "PASSWORD=slash-value" > "$odd/.env.a\\b"
mkdir -p "$odd/di\"r"
printf '%s\n' "PASSWORD=nested-value" > "$odd/di\"r/.env"
printf '%s\n' "ordinary" > "$odd/not\".env"
git -C "$odd" add -A
for context in commit-context branch-context; do
    if [ "$context" = branch-context ]; then
        git -C "$odd" switch -q -c topic
        git -C "$odd" commit -q -m "chore: odd names" --no-verify
    fi
    run "$odd" "$context"
    for value in quoted newline slash nested; do
        assert_not_contains "$context leaves out the $value secret" "$OUT" "$value-value"
    done
    assert_contains "$context keeps a file only named after one" "$OUT" "+ordinary"
done
