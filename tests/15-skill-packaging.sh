# shellcheck shell=bash
# Sourced by test-git-pilot.sh, which defines the helpers and the shared state.

section "Skill packaging"

skill_md="$SKILL_DIR/SKILL.md"
if [ -f "$skill_md" ]; then pass "SKILL.md exists"; else fail "SKILL.md exists"; fi
frontmatter=$(awk 'NR == 1 && $0 == "---" { inside = 1; next } inside && $0 == "---" { exit } inside { print }' "$skill_md")
assert_contains "SKILL.md name matches its directory" "$frontmatter" "name: $(basename "$SKILL_DIR")"
if printf '%s\n' "$frontmatter" | grep -Eq '^description: .{40,}'; then pass "SKILL.md has a description"; else fail "SKILL.md has a description"; fi

if cmp -s "$GIT_PILOT" "$SKILL_DIR/scripts/git-pilot.sh"; then
    pass "bundled skill script matches script.sh"
else
    fail "bundled skill script matches script.sh (run: cp script.sh skills/git-pilot/scripts/git-pilot.sh)"
fi
if [ -x "$SKILL_DIR/scripts/git-pilot.sh" ]; then pass "bundled skill script is executable"; else fail "bundled skill script is executable"; fi

run "$TEST_DIR" --help
while IFS= read -r cmd; do
    assert_contains "SKILL.md command '$cmd' exists in --help" "$OUT" "$cmd"
done < <(grep -oE 'git-pilot\.sh [a-z-]+' "$skill_md" | awk '{print $2}' | sort -u)

# The one model call is ai_message, behind '<type> --ai'; the skill never makes one.
model_call='claude -p|codex exec|api\.(openai|anthropic|mistral)|generativelanguage'
# model_calls <inside|outside> <script>: its model calls, in ai_message or out of
# it. Everything is read: grep -q would end the pipe early, and pipefail would
# then turn a match into "none".
model_calls() {
    awk -v part="$1" '/^ai_message\(\) \{/ { inside = 1 }
        (part == "inside") == (inside == 1) { print }
        inside && /^\}/ { inside = 0 }' "$2" | grep -E "$model_call"
}
assert_eq "no model calls in the CLI outside '<type> --ai'" "$(model_calls outside "$GIT_PILOT")" ""
assert_eq "no model calls in the skill" "$(grep -E "$model_call" "$skill_md")" ""
assert_contains "'<type> --ai' calls the claude CLI by default" "$(model_calls inside "$GIT_PILOT")" "claude -p"
{ printf '%s\n' "claude -p hello"; cat "$GIT_PILOT"; } > "$TEST_DIR/with-model-call.sh"
assert_eq "a model call added anywhere else would be seen" "$(model_calls outside "$TEST_DIR/with-model-call.sh")" "claude -p hello"
