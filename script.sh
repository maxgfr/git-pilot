#!/bin/bash

# ==============================================================================
#  git-pilot
#  Deterministic Git helpers for the git-pilot agent skill.
#  The agent running the skill writes commit messages and resolves conflicts;
#  this script never calls a model, except '<type> --ai', which runs the
#  user's command. stdout is data, stderr is diagnostics.
# ==============================================================================

set -euo pipefail

# Text tools work on bytes. Under a UTF-8 locale, the macOS awk, sed, tr and
# grep abort on bytes that are not valid UTF-8 (a Latin-1 file in a diff),
# which would silently truncate what the checks see. Git keeps the user's locale.
awk() { LC_ALL=C command awk "$@"; }
grep() { LC_ALL=C command grep "$@"; }
sed() { LC_ALL=C command sed "$@"; }
tr() { LC_ALL=C command tr "$@"; }
cut() { LC_ALL=C command cut "$@"; }
sort() { LC_ALL=C command sort "$@"; }
comm() { LC_ALL=C command comm "$@"; }

VERSION="2.3.2"

# Exit codes
EXIT_ERROR=1
EXIT_CONFLICTS=2
EXIT_REBASE_STOPPED=3
EXIT_PUSH_REJECTED=4
EXIT_FLAGGED=5

# --- Colors (stderr only) ---
if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    BLUE='\033[0;34m'
    YELLOW='\033[1;33m'
    NC='\033[0m'
else
    RED=''
    GREEN=''
    BLUE=''
    YELLOW=''
    NC=''
fi

log_info() {
    printf "${BLUE}[INFO]${NC} %s\n" "$1" >&2
}

log_success() {
    printf "${GREEN}[OK]${NC} %s\n" "$1" >&2
}

log_warn() {
    printf "${YELLOW}[WARN]${NC} %s\n" "$1" >&2
}

log_error() {
    printf "${RED}[ERROR]${NC} %s\n" "$1" >&2
}

die() {
    log_error "$1"
    exit "${2:-$EXIT_ERROR}"
}

print_usage() {
    cat <<'EOF'
git-pilot — deterministic Git helpers for the git-pilot agent skill

Usage: git-pilot.sh <command> [options]

Commit:
  status                              Staged, unstaged and untracked files with line counts and sizes
  commit-context [-a]                 Print staged files, warnings, conventions, recent subjects
                                      and the staged diff (-a stages all changes first)
  commit (-F <file|-> | -m <msg>) [--dry-run] [--push] [--allow-flagged]
                                      Commit the staged changes with the given message

Quick commit:
  <type> [--ai] [--dry-run] [--no-push] [--allow-flagged]
                                      Stage all changes (unless some are staged), commit them as
                                      '<type>: ...' and push. The message names the files, or is
                                      written by GIT_PILOT_AI_CMD with --ai. <type> is one of
                                      feat fix docs style refactor perf test build ci chore revert,
                                      a type in GIT_PILOT_TYPES, or one the recent history uses

Pull request:
  branch-context [--base <ref>]       Print the branch's commits, diff stat and diff against its base
                                      (default: origin/HEAD, then main or master)

Conflicts:
  conflicts                           List files with unresolved conflicts
  merge-context                       Print merge, rebase, cherry-pick or revert context for conflict resolution
  take <ours|theirs|both> <file>...   Resolve every conflict in the files with one strategy and stage them
  mark-resolved <file>...             Stage files after checking no conflict markers remain

Sync:
  rebase start                        git pull --rebase
  rebase continue                     Continue the rebase after conflicts are resolved
  rebase abort                        Abort the rebase in progress
  push                                Push the current branch (sets its upstream on the first push)

Other:
  -v, --version                       Show version
  -h, --help                          Show this help

Exit codes:
  0 success, 1 error, 2 conflict markers or unmerged files present,
  3 rebase stopped on conflicts, 4 push rejected because the remote is ahead (run 'rebase start' first),
  5 staged files flagged as secrets or large files (see 'commit-context')

Environment:
  GIT_PILOT_DIFF_BUDGET               Max diff characters printed (default 16000)
  GIT_PILOT_MAX_FILE_SIZE             Staged file size flagged as large, in bytes (default 5242880)
  GIT_PILOT_GITLEAKS                  0 to skip gitleaks, which also scans staged changes when installed
  GIT_PILOT_GITLEAKS_TIMEOUT          Seconds gitleaks may run before it is stopped (default 60)
  GIT_PILOT_TYPES                     Extra quick commit types, space-separated (e.g. "wip deps")
  GIT_PILOT_AI_CMD                    Command run by '<type> --ai': reads the prompt on stdin, prints the
                                      message (default: the claude CLI with the haiku model)
  NO_COLOR                            Set to disable colors in diagnostics
  The sizes and the timeout must be non-negative integers; any other value is an error.
EOF
}

# ==============================================================================
#  Git helpers
# ==============================================================================

check_git_repo() {
    command -v git >/dev/null 2>&1 || die "git is not installed."
    # rev-parse succeeds inside .git and in bare repositories too: it prints "false".
    local inside
    inside=$(git rev-parse --is-inside-work-tree 2>/dev/null) || die "Not inside a git repository."
    [ "$inside" = true ] || die "Not inside a work tree (bare repository or .git directory)."
}

git_dir() {
    git rev-parse --git-dir 2>/dev/null || echo ".git"
}

# Top of the working tree. Paths are printed relative to it and repository
# files are looked up from it, so commands behave the same from any directory.
repo_root() {
    git rev-parse --show-toplevel
}

# Name of the checked-out branch, or "detached HEAD".
current_branch() {
    local branch
    branch=$(git branch --show-current 2>/dev/null || true)
    printf '%s\n' "${branch:-detached HEAD}"
}

# git for output that is printed or parsed: no colors, no signatures in logs,
# unquoted non-ASCII paths, and diffs of the whole repository (diff.relative
# would limit them to the current directory) in Git's own order (a missing
# diff.orderFile would make every diff fail), whatever the user's configuration says.
git_plain() {
    git -c color.ui=never -c color.diff=never -c core.quotePath=false \
        -c diff.relative=false -c diff.orderFile=/dev/null -c log.showSignature=false "$@"
}

# git with a path the user named: a pathspec such as "*.txt" or ":/" is the
# literal file name, never a pattern that would reach other files.
git_path() {
    GIT_LITERAL_PATHSPECS=1 git_plain "$@"
}

# True when Git prints path $1 quoted: it has a double quote, a backslash or a
# control character (core.quotePath=false leaves other non-ASCII bytes alone).
needs_quoting() {
    # Bytes, as Git sees them: in a UTF-8 locale U+0085 would count as a control.
    local LC_ALL=C
    case "$1" in
        *[\"\\]*|*[[:cntrl:]]*) return 0 ;;
    esac
    return 1
}

# Print path $1 the way Git does, so that every list names a file the same way
# and take and mark-resolved accept it back.
quote_path() {
    local path="$1"
    if ! needs_quoting "$path"; then
        printf '%s\n' "$path"
        return 0
    fi
    # The common escapes in Bash; awk only for the rare other control bytes,
    # which need octal. Through the environment: awk -v would read backslashes.
    local LC_ALL=C
    path=${path//\\/\\\\}
    path=${path//\"/\\\"}
    path=${path//$'\t'/\\t}
    path=${path//$'\n'/\\n}
    path=${path//$'\r'/\\r}
    case "$path" in
        *[[:cntrl:]]*)
            GIT_PILOT_PATH="$1" awk "$AWK_JSON_TO_GIT_PATH"'BEGIN { print git_quote(ENVIRON["GIT_PILOT_PATH"]) }' ;;
        *) printf '"%s"\n' "$path" ;;
    esac
}

# The raw diff that the safety checks read: the stored bytes, without textconv
# filters that could fail or rewrite the content, and with
# the a/ b/ prefixes that the parsers expect whatever diff.noprefix says. A
# failure is returned, never hidden: a check must not pass on a diff it did not see.
scan_diff() {
    git_plain diff -U0 --no-color --no-ext-diff --no-textconv \
        --src-prefix=a/ --dst-prefix=b/ "$@"
}

# awk function: the path of a "+++ b/<path>" diff header, without the prefix.
# Git quotes a path containing a double quote, a backslash or a control
# character ("+++ \"b/a\\\"b\""): it is kept quoted, as "git diff --name-only"
# prints it, so that both lists name the file the same way.
AWK_HEADER_PATH='function header_path(line,   p) {
    p = substr(line, 5); sub(/\t$/, "", p)
    if (substr(p, 1, 1) == "\"") { sub(/^"b\//, "\"", p); return p }
    return substr(p, 3)
}'

# scan_diff of the whole repository for the safety checks. A "-diff" attribute (a
# lock file, generated code) makes Git say "Binary files differ": those files are
# scanned as text too. One declared "binary" is taken at its word.
scan_changes() {
    local list attrs path attr value unset="" hidden=() i rc=0
    scan_diff "$@" -- || return 1
    list=$(mktemp) && attrs=$(mktemp) || return 1
    git_plain diff --name-only --no-renames -z "$@" -- > "$list" &&
        git_plain -C "$(repo_root)" check-attr -z --stdin diff binary < "$list" > "$attrs" || rc=1
    while IFS= read -r -d '' path && IFS= read -r -d '' attr && IFS= read -r -d '' value; do
        case "$attr=$value" in
            diff=*) unset=$value ;;
            binary=set) ;;
            *) [ "$unset" != unset ] || hidden+=(":(top,literal)$path") ;;
        esac
    done < "$attrs"
    rm -f "$list" "$attrs"
    # In groups: there can be more names than a command line holds.
    for ((i = 0; i < ${#hidden[@]} && rc == 0; i += 200)); do
        scan_diff --text "$@" -- "${hidden[@]:i:200}" || rc=1
    done
    return "$rc"
}

rebase_in_progress() {
    local dir
    dir=$(git_dir)
    [ -d "$dir/rebase-merge" ] || [ -d "$dir/rebase-apply" ]
}

unmerged_files() {
    git_plain diff --name-only --diff-filter=U 2>/dev/null || true
}

# Sorted, unique "path<TAB>marker line" pairs, from the index and the working
# tree, for conflict marker lines that commit (or tree) $1 does not have.
# Streamed: with pipefail, a failing git diff still fails the whole pipeline.
# NUL bytes are dropped first: GNU grep would treat the stream as binary and
# print nothing, and macOS awk cuts a line at its first NUL.
marker_lines_against() {
    { scan_changes --cached "$1" && scan_changes "$1"; } | tr -d '\000' | awk "$AWK_HEADER_PATH"'
             /^diff --git / { in_hunk = 0; next }
             /^@@ / { in_hunk = 1; next }
             !in_hunk && /^\+\+\+ / { file = header_path($0); next }
             in_hunk && /^\+((<+|>+|\|+)( |\r?$)|=+\r?$)/ { print file "\t" substr($0, 2) }' | sort -u
}

# Files where an unfinished resolution left conflict markers: marker lines that
# are new compared with HEAD and with the other side of the operation in
# progress. Marker lines that a side already had (merge fixtures, documentation
# about conflicts) are content, not leftovers, and never block a commit.
leftover_marker_files() {
    # Compared line by line, not file by file: when each side added its own
    # fixture line to the same file, neither line is a leftover.
    local refs=() ref lines i
    if git rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null; then
        refs+=(HEAD)
    else
        refs+=("$(git hash-object -t tree /dev/null)")
    fi
    for ref in MERGE_HEAD CHERRY_PICK_HEAD REBASE_HEAD 'REVERT_HEAD^'; do
        if git rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1; then
            refs+=("$ref")
        fi
    done

    # Every step must succeed: a scan that fails half way would report fewer
    # files than there are, and let conflict markers be committed.
    local other
    lines=$(marker_lines_against "${refs[0]}") || return 1
    for ((i = 1; i < ${#refs[@]}; i++)); do
        [ -n "$lines" ] || break
        other=$(marker_lines_against "${refs[$i]}") || return 1
        lines=$(comm -12 <(printf '%s\n' "$lines") <(printf '%s\n' "$other")) || return 1
    done
    [ -n "$lines" ] || return 0
    lines=$(printf '%s\n' "$lines" | keep_marker_size) || return 1
    [ -z "$lines" ] || printf '%s\n' "$lines" | cut -f1 | awk '!seen[$0]++'
}

# Filter "path<TAB>line" pairs on stdin, keeping the lines whose marker has the
# size Git uses for that file: 7, or its conflict-marker-size attribute.
keep_marker_size() {
    local pairs sizes
    pairs=$(cat)
    [ -n "$pairs" ] || return 0
    # One check-attr for every file. A name Git prints quoted keeps size 7.
    sizes=$(printf '%s\n' "$pairs" | cut -f1 | awk '!seen[$0]++' |
        git_plain -C "$(repo_root)" check-attr --stdin conflict-marker-size) || return 1
    printf '%s\n@@git-pilot-sizes-end@@\n%s\n' "$sizes" "$pairs" | awk '
        !done && $0 == "@@git-pilot-sizes-end@@" { done = 1; next }
        !done {
            i = index($0, ": conflict-marker-size: ")
            if (i) { value = substr($0, i + 24); if (value ~ /^\+?[0-9]+$/ && value + 0 > 0) size[substr($0, 1, i - 1)] = value + 0 }
            next
        }
        {
            tab = index($0, "\t"); path = substr($0, 1, tab - 1); line = substr($0, tab + 1)
            match(line, /^(<+|>+|\|+|=+)/)
            n++; row[n] = $0; row_path[n] = path; row_len[n] = RLENGTH; row_char[n] = substr(line, 1, 1)
            seen[path, substr(line, 1, 1), RLENGTH] = 1
        }
        END {
            for (k = 1; k <= n; k++) {
                path = row_path[k]; len = row_len[k]
                if (row_char[k] == "=") continue
                if (len == ((path in size) ? size[path] : 7) || ((path, "<", len) in seen && (path, "=", len) in seen && (path, ">", len) in seen)) print row[k]
            }
        }'
}

# Unmerged files plus files where a resolution left conflict markers. Exits
# with an error rather than return an incomplete list.
conflicted_files() {
    local unmerged leftover
    unmerged=$(unmerged_files)
    leftover=$(leftover_marker_files) || die "Could not scan the changes for conflict markers."
    printf '%s\n%s\n' "$unmerged" "$leftover" | awk '$0 != "" && !seen[$0]++'
}

is_unmerged() {
    [ -n "$(git_path ls-files -u -- "$1" 2>/dev/null)" ]
}

# True when the index holds stage $2 of unmerged file $1 (2 is ours, 3 is theirs).
# "git ls-files -u" prints "<mode> <blob> <stage><TAB><path>".
has_stage() {
    git_path ls-files -u -- "$1" 2>/dev/null | awk -v stage="$2" '$3 == stage { found = 1 } END { exit !found }'
}

# True when neither side of the unmerged file $1 deleted it.
has_both_sides() {
    has_stage "$1" 2 && has_stage "$1" 3
}

# The file is read from stdin so that awk never parses its name as an
# assignment. Markers are matched as Git writes them, with LF or CRLF endings.
# awk reads the whole file: stopping at the first match would kill tr with
# SIGPIPE on a large file, and pipefail would turn that into "no markers".
file_has_markers() {
    local size
    size=$(marker_size "$1")
    tr -d '\000' < "$1" |
        awk -v size="$size" "$AWK_MARKER_FUNCS"'BEGIN { re = marker_re(size) } $0 ~ re { found = 1 }
            # Markers of another size: the attribute changed since Git wrote them.
            /^<+( |\r?$)/ { match($0, /^<+/); opened[RLENGTH] = 1 }
            /^=+\r?$/ { match($0, /^=+/); if (RLENGTH in opened) split_at[RLENGTH] = 1 }
            /^>+( |\r?$)/ { match($0, /^>+/); if (RLENGTH in split_at) found = 1 }
            END { exit !found }'
}

# awk functions. marker_re(size) matches a line shaped like an opening, base or
# closing conflict marker of that size (7 unless the conflict-marker-size
# attribute says otherwise), followed by a space or the end of the line.
# "=======" alone is left out: it is also a heading underline.
AWK_MARKER_FUNCS='
function repeat(c, n,   out) { out = ""; while (n-- > 0) out = out c; return out }
function marker_re(size) { return "^(" repeat("<", size) "|" repeat(">", size) "|" repeat("\\|", size) ")( |\r?$)" }
' 

# Exit with EXIT_CONFLICTS when conflicts remain, listing them on stderr.
require_no_conflicts() {
    local files
    files=$(conflicted_files)
    [ -z "$files" ] && return 0

    log_error "Unresolved conflicts in $(printf '%s\n' "$files" | wc -l | xargs) file(s):"
    printf '%s\n' "$files" | sed 's/^/  /' >&2
    log_warn "Resolve them (edit + 'mark-resolved', or 'take <ours|theirs|both>') before committing."
    exit "$EXIT_CONFLICTS"
}

# Print the setting held by environment variable $1 (default $2), which must be
# a non-negative integer. A bad value is an error rather than a silent default:
# it would otherwise switch off the check it configures.
int_setting() {
    local name="$1" value
    value="${!name:-$2}"
    case "$value" in
        ''|*[!0-9]*) die "$name must be a non-negative integer, got: $value" ;;
    esac
    [ "${#value}" -le 15 ] || die "$name is too large: $value"
    printf '%s\n' "$((10#$value))"
}

# Read once in main, before any command runs.
DIFF_BUDGET=16000       # Max chars of diff printed for the agent (~4K tokens)
MAX_FILE_SIZE=5242880   # Staged file size flagged as large, in bytes
GITLEAKS_TIMEOUT=60     # Seconds gitleaks may take before it is stopped

load_settings() {
    DIFF_BUDGET=$(int_setting GIT_PILOT_DIFF_BUDGET "$DIFF_BUDGET") || exit "$EXIT_ERROR"
    MAX_FILE_SIZE=$(int_setting GIT_PILOT_MAX_FILE_SIZE "$MAX_FILE_SIZE") || exit "$EXIT_ERROR"
    GITLEAKS_TIMEOUT=$(int_setting GIT_PILOT_GITLEAKS_TIMEOUT "$GITLEAKS_TIMEOUT") || exit "$EXIT_ERROR"
}

# Usage: truncate_diff <diff> <stat shown when the diff is truncated>
# A diff over the budget is cut per file: the smallest file diffs are kept whole
# (most information per character) and printed in their original order.
truncate_diff() {
    local diff="$1"
    local stat="$2"
    local budget="$DIFF_BUDGET"
    local length=${#diff}

    # Fits in budget — send as-is
    if [ "$length" -le "$budget" ]; then
        printf '%s\n' "$diff"
        return
    fi

    # A stat with one line per file can outgrow the budget on its own: keep its summary line.
    if [ "${#stat}" -gt $((budget / 2)) ]; then
        stat="${stat##*$'\n'}"
    fi
    local header="File diffs (most relevant):"$'\n'
    if [ -n "$stat" ]; then
        header="Changes overview:"$'\n'"${stat}"$'\n\n'"${header}"
    fi
    # Room left for file diffs once the header and the closing notice (~80 chars) are counted.
    local available=$((budget - ${#header} - 80))
    [ "$available" -gt 0 ] || available=0

    # Pass 1, linear in the diff: the size of each file diff (each starts with
    # "diff --git") as "index size", smallest first, then the indexes that fit.
    # awk counts bytes or characters depending on the implementation; bytes only
    # overestimate, so the budget holds either way.
    local selection skipped keep
    selection=$(printf '%s\n' "$diff" |
        awk '/^diff --git / { if (n) print n, size; n++; size = 0 }
             { if (!n) n = 1; size += length($0) + 1 }
             END { if (n) print n, size }' |
        sort -k2,2n -k1,1n |
        awk -v available="$available" '
             { if (used + $2 <= available) { used += $2; keep = keep " " $1 } else skipped++ }
             END { print skipped + 0 " " keep }')
    skipped=${selection%% *}
    keep=${selection#* }

    printf '%s' "$header"
    if [ -n "${keep// /}" ]; then
        # Pass 2: print the kept file diffs, numbered exactly as in pass 1.
        printf '%s\n' "$diff" |
            awk -v keep="$keep " '/^diff --git / { n++ } { if (!n) n = 1 } index(keep, " " n " ")'
        printf '\n%s\n' "[... ${skipped} large file(s) omitted — ${length} chars total]"
    else
        # Not even the smallest file diff fits: show the start of the diff.
        printf '%s\n' "${diff:0:$available}"
        printf '\n%s\n' "[... ${skipped} large file(s) omitted, diff cut to fit — ${length} chars total]"
    fi
}

gather_merge_context() {
    local budget=8000
    local ctx=""

    # Resolve actual git dir (supports worktrees where .git is a file)
    local dir
    dir=$(git_dir)

    ctx+="Current branch: $(current_branch)"$'\n'

    # Detect merge vs rebase and gather incoming branch info
    if [ -f "$dir/MERGE_HEAD" ]; then
        local merge_head
        merge_head=$(head -1 "$dir/MERGE_HEAD")
        local merge_msg=""
        [ -f "$dir/MERGE_MSG" ] && merge_msg=$(head -1 "$dir/MERGE_MSG")
        ctx+="Merge in progress: $merge_msg"$'\n'
        ctx+="Merge head: $merge_head"$'\n'
        ctx+="Ours = HEAD (current branch), theirs = the branch being merged in."$'\n'

        # Commits from incoming branch (what's being merged in)
        local incoming_log
        incoming_log=$(git_plain log --oneline -10 "$merge_head" --not HEAD 2>/dev/null || true)
        if [ -n "$incoming_log" ]; then
            ctx+=$'\n'"Incoming commits (theirs):"$'\n'"$incoming_log"$'\n'
        fi

        # Commits from current branch (ours)
        local our_log
        our_log=$(git_plain log --oneline -10 HEAD --not "$merge_head" 2>/dev/null || true)
        if [ -n "$our_log" ]; then
            ctx+=$'\n'"Current branch commits (ours):"$'\n'"$our_log"$'\n'
        fi

        # Diff stats from both sides to understand scope of changes
        local merge_base
        merge_base=$(git merge-base HEAD "$merge_head" 2>/dev/null || true)
        if [ -n "$merge_base" ]; then
            local ours_stat
            ours_stat=$(git_plain diff --stat "$merge_base" HEAD 2>/dev/null || true)
            if [ -n "$ours_stat" ]; then
                ctx+=$'\n'"Changes on current branch (ours):"$'\n'"$ours_stat"$'\n'
            fi
            local theirs_stat
            theirs_stat=$(git_plain diff --stat "$merge_base" "$merge_head" 2>/dev/null || true)
            if [ -n "$theirs_stat" ]; then
                ctx+=$'\n'"Changes on incoming branch (theirs):"$'\n'"$theirs_stat"$'\n'
            fi
        fi

    elif rebase_in_progress; then
        ctx+="Rebase in progress."$'\n'
        ctx+="Ours = the upstream commits being rebased onto, theirs = the local commit being replayed."$'\n'
        local rebase_dir=""
        [ -d "$dir/rebase-merge" ] && rebase_dir="$dir/rebase-merge"
        [ -d "$dir/rebase-apply" ] && rebase_dir="$dir/rebase-apply"

        if [ -n "$rebase_dir" ]; then
            [ -f "$rebase_dir/head-name" ] && ctx+="Rebasing: $(cat "$rebase_dir/head-name")"$'\n'
            [ -f "$rebase_dir/onto" ] && ctx+="Onto: $(git_plain log --oneline -1 "$(cat "$rebase_dir/onto")" 2>/dev/null || true)"$'\n'
            if [ -f "$rebase_dir/message" ]; then
                ctx+="Current patch: $(head -3 "$rebase_dir/message")"$'\n'
            fi
        fi

    # After the rebase check: a rebase replays commits with the same machinery
    # and can leave a CHERRY_PICK_HEAD of its own.
    elif [ -f "$dir/CHERRY_PICK_HEAD" ]; then
        ctx+="Cherry-pick in progress: $(git_plain log --oneline -1 CHERRY_PICK_HEAD 2>/dev/null || true)"$'\n'
        ctx+="Ours = HEAD (current branch), theirs = the commit being picked."$'\n'
        ctx+="Once resolved and staged, finish with: git -c core.editor=true cherry-pick --continue"$'\n'
        ctx+=$'\n'"Changes of the picked commit (theirs):"$'\n'"$(git_plain show --stat --format= CHERRY_PICK_HEAD 2>/dev/null || true)"$'\n'

    elif [ -f "$dir/REVERT_HEAD" ]; then
        ctx+="Revert in progress: $(git_plain log --oneline -1 REVERT_HEAD 2>/dev/null || true)"$'\n'
        ctx+="Ours = HEAD (current branch), theirs = the state before the reverted commit."$'\n'
        ctx+="Once resolved and staged, finish with: git -c core.editor=true revert --continue"$'\n'
        ctx+=$'\n'"Changes of the reverted commit (being undone):"$'\n'"$(git_plain show --stat --format= REVERT_HEAD 2>/dev/null || true)"$'\n'

    else
        # No active merge/rebase — just provide recent history for context
        local recent_log
        recent_log=$(git_plain log --oneline -10 2>/dev/null || true)
        if [ -n "$recent_log" ]; then
            ctx+=$'\n'"Recent commits:"$'\n'"$recent_log"$'\n'
        fi
    fi

    # Truncate to budget
    if [ "${#ctx}" -gt "$budget" ]; then
        ctx="${ctx:0:$budget}"$'\n'"[... context truncated]"
    fi

    printf '%s\n' "$ctx"
}

# Rewrite a file in place, keeping its mode. The file is read from stdin:
# as an operand, awk would treat a name like "key=value.txt" as an assignment.
rewrite_with_awk() {
    local file="$1" program="$2" side="${3:-}" size="${4:-7}" final_nl="${5:-}"
    local tmp
    tmp=$(mktemp)
    # Unless the caller knows better, end the result as the file ends now.
    if [ -z "$final_nl" ]; then
        final_nl=0
        if [ -s "$file" ] && [ -z "$(tail -c 1 "$file")" ]; then
            final_nl=1
        fi
    fi
    if ! awk -v side="$side" -v size="$size" -v final_nl="$final_nl" "$program" < "$file" > "$tmp"; then
        rm -f "$tmp"
        die "Could not rewrite $file: left as it was."
    fi
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

# Resolve every conflict hunk of file $1, keeping side $2 (ours, theirs or both).
# A hunk is "<<<<<<< ours ||||||| base ======= theirs >>>>>>>". Each marker is
# matched exactly as Git writes it, and only where it can occur: a line such as
# "==========" (a heading underline) or "=======" inside their side is content.
#
# With side "count", print the number of hunks instead, or -1 when the file
# cannot be resolved safely: an unterminated hunk, a second "=======" or a
# nested "<<<<<<<" in one hunk, or a ">>>>>>>" or "|||||||" outside any hunk
# (a marker-shaped line in the content makes the split ambiguous). The same
# program does both, so the check matches the rewrite.
# shellcheck disable=SC2016  # an awk program: $0 is awk's, not the shell's
AWK_HUNKS='
    function repeat(c, n,   out) { out = ""; while (n-- > 0) out = out c; return out }
    BEGIN {
        if (size + 0 < 1) size = 7
        keep_ours = (side != "theirs"); keep_theirs = (side != "ours")
        re_open = "^" repeat("<", size) "( |\r?$)"
        re_base = "^" repeat("\\|", size) "( |\r?$)"
        re_sep = "^" repeat("=", size) "\r?$"
        re_close = "^" repeat(">", size) "( |\r?$)"
    }
    state == 1 && $0 ~ re_open { bad = 1 }
    state == 3 && $0 ~ re_sep { bad = 1 }
    state == 0 && ($0 ~ re_close || $0 ~ re_base) { bad = 1 }
    state == 0 && $0 ~ re_open { state = 1; hunks++; next }
    state == 1 && $0 ~ re_base { state = 2; next }
    (state == 1 || state == 2) && $0 ~ re_sep { state = 3; next }
    state == 3 && $0 ~ re_close { state = 0; next }
    side == "count" { next }
    # Lines are joined rather than ended, so that a file without a final
    # newline stays without one.
    state == 0 || (state == 1 && keep_ours) || (state == 3 && keep_theirs) { printf "%s%s", nl, $0; nl = "\n" }
    END {
        if (state) bad = 1
        if (side == "count") print (bad ? -1 : hunks + 0)
        else if (bad) exit 3
        else if (nl != "" && final_nl) printf "\n"
    }'

# Usage: resolve_keep <file> <ours|theirs|both> [<1|0: end with a newline>]
resolve_keep() {
    rewrite_with_awk "$1" "$AWK_HUNKS" "$2" "$(marker_size "$1")" "${3:-}"
}

# For unmerged file $1 whose last hunk ends the file, print 1 or 0: whether the
# version kept for side $2 ends with a newline. Git always ends a closing
# marker with one, so the file itself cannot tell. Prints nothing otherwise.
final_newline_of_side() {
    local file="$1" side="$2" size stage=3 blob
    size=$(marker_size "$file")
    tail -n 1 "$file" | awk -v size="$size" "$AWK_MARKER_FUNCS"'
        BEGIN { re = "^" repeat(">", size) "( |\r?$)" } $0 ~ re { found = 1 } END { exit !found }' || return 0
    [ "$side" != ours ] || stage=2
    blob=$(git_path ls-files -u -- "$file" | awk -v stage="$stage" '$3 == stage { print $2 }')
    [ -n "$blob" ] || return 0
    if [ -n "$(git cat-file blob "$blob" | tail -c 1)" ]; then
        printf '0\n'
    else
        printf '1\n'
    fi
}

# Length of the conflict markers Git writes in file $1 (attribute
# conflict-marker-size, 7 by default).
marker_size() {
    local size
    size=$(git_path check-attr conflict-marker-size -- "$1" 2>/dev/null | sed 's/.*: //')
    size=${size#+}
    case "$size" in
        ''|*[!0-9]*|??????*) size=7 ;;
    esac
    size=$((10#$size))
    [ "$size" -gt 0 ] || size=7
    printf '%s\n' "$size"
}

# True when file $1 contains a NUL byte: awk would cut lines there.
has_nul() {
    [ "$(tr -d '\000' < "$1" | wc -c)" -ne "$(wc -c < "$1")" ]
}

# Number of conflict hunks in file $1, or -1 when it cannot be resolved safely.
count_hunks() {
    local size
    size=$(marker_size "$1")
    awk -v side=count -v size="$size" "$AWK_HUNKS" < "$1"
}

# True unless Git object $1 (a blob id, or "<commit>:<path>") can be read and
# has no line shaped like a conflict marker. Such lines in a version of the
# file are content (a merge fixture, documentation) that a marker-based rewrite
# would mangle; a version that cannot be read counts as one that has them, so
# that callers refuse rather than guess.
object_may_have_markers() {
    local size="${2:-7}" tmp
    tmp=$(mktemp)
    if ! git cat-file blob "$1" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        return 0
    fi
    if tr -d '\000' < "$tmp" |
        awk -v size="$size" "$AWK_MARKER_FUNCS"'BEGIN { re = marker_re(size) } $0 ~ re { found = 1 } END { exit !found }'; then
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# True unless every version of unmerged file $1 in the index (base, ours,
# theirs) is free of marker-shaped lines.
stages_may_have_markers() {
    local blob stage size
    size=$(marker_size "$1")
    # "git ls-files -u" prints "<mode> <blob> <stage><TAB><path>". The base
    # (stage 1) is not checked: its lines only appear in a base section, which
    # take drops, and in a criss-cross merge Git builds it with nested markers.
    while read -r _ blob stage _; do
        [ "$stage" != 1 ] || continue
        if object_may_have_markers "$blob" "$size"; then
            return 0
        fi
    done < <(git_path ls-files -u -- "$1")
    return 1
}

# True unless root-relative path $1 can be read in HEAD and in the other side of
# the operation in progress, and neither version has marker-shaped lines. With
# no operation in progress (a leftover from "git stash pop", say) or a path the
# other side does not have (a rename), the other version cannot be checked.
committed_versions_may_have_markers() {
    local ref others=0 size
    size=$(marker_size "$(repo_root)/$1")
    object_may_have_markers "HEAD:$1" "$size" && return 0
    for ref in MERGE_HEAD CHERRY_PICK_HEAD REBASE_HEAD 'REVERT_HEAD^'; do
        git rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1 || continue
        others=$((others + 1))
        object_may_have_markers "$ref:$1" "$size" && return 0
    done
    [ "$others" -eq 0 ]
}


# Resolve and stage an unmerged file that has no conflict markers (binary file,
# or deleted on one side) by taking one side's whole version. When that side
# deleted the file, taking it means deleting the file.
take_whole_side() {
    local strategy="$1" file="$2" stage=2
    [ "$strategy" = ours ] || stage=3

    if has_stage "$file" "$stage"; then
        git_path checkout "--$strategy" -- "$file" || die "Could not check out the '$strategy' version of: $file"
        git_path add -- "$file" || die "Could not stage: $file"
    else
        git_path rm -q -- "$file" >&2 || die "Could not remove: $file"
        log_info "Deleted, as on the '$strategy' side: $file"
    fi
}

# True when Git knows path $1: it exists, or the index has it.
path_known() {
    [ -e "$1" ] || [ -L "$1" ] || [ -n "$(git_path ls-files -- "$1" 2>/dev/null)" ]
}

# Set RESOLVED to the path that argument $1 names. Paths are printed relative to
# the repository root but typed relative to the current directory. Accept both,
# and the quoted form Git prints for unusual names ("a\"b.txt"). When both
# readings name a file, the one in conflict wins. Not printed: a command
# substitution would drop the newlines that end a name.
resolve_path() {
    local path="$1" root
    case "$path" in
        \"*\")
            path=${path#\"}
            path=${path%\"}
            path=${path//\\\"/\"}
            printf -v path '%b' "$path"
            ;;
    esac
    RESOLVED=$path
    case "$path" in
        /*) return 0 ;;
    esac
    root=$(repo_root)
    if path_known "$path"; then
        if [ "$root/$path" -ef "$path" ] || ! path_known "$root/$path" ||
            is_unmerged "$path" || ! is_unmerged "$root/$path"; then
            return 0
        fi
    fi
    if path_known "$root/$path"; then
        RESOLVED=$root/$path
    fi
}

# ==============================================================================
#  Staging guard and conventions
# ==============================================================================

# File names that hold secrets, and those that only show what one looks like.
SECRET_NAME='^(\.env(\..*)?|.*\.(pem|key|p12|pfx|keystore|jks)|id_(rsa|dsa|ecdsa|ed25519)|\.netrc|\.pgpass|\.htpasswd)$'
EXAMPLE_NAME='^\.env\.(example|sample|template|dist)$'

# A heuristic for well-known token formats, not a secret scanner. Short prefixes
# must start a word: "sk-" also ends ordinary ones (mask-, risk-, task-).
token_patterns=(
    '(^|[^A-Za-z0-9])AKIA[0-9A-Z]{16}'                                  # AWS access key id
    '-----BEGIN ([A-Z]+ )?PRIVATE KEY( BLOCK)?-----'                    # PEM or PGP private key
    'gh[pousr]_[A-Za-z0-9]{36}'                                         # GitHub token
    'github_pat_[A-Za-z0-9_]{22}'                                       # GitHub fine-grained token
    'glpat-[A-Za-z0-9_-]{20}'                                           # GitLab personal access token
    'xox[abprs]-[A-Za-z0-9-]{10}'                                       # Slack token
    'hooks\.slack\.com/services/T[A-Za-z0-9_]+/B[A-Za-z0-9_]+/[A-Za-z0-9_]{20}'  # Slack webhook
    '(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{32}'                            # OpenAI, Anthropic and similar
    '(^|[^A-Za-z0-9_])[sr]k_live_[A-Za-z0-9]{24}'                       # Stripe live key
    'AIza[0-9A-Za-z_-]{35}'                                             # Google API key
    '(^|[^A-Za-z0-9_])npm_[A-Za-z0-9]{36}'                              # npm token
    'pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_-]{50}'                             # PyPI token
    '(^|[^A-Za-z0-9_])hf_[A-Za-z0-9]{34}'                               # Hugging Face token
    '(^|[^A-Za-z0-9_])SG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}'         # SendGrid key
    '(^|[^A-Za-z0-9_])do[pors]_v1_[a-f0-9]{64}'                         # DigitalOcean token
)
TOKEN_PATTERN=$(IFS='|'; printf '%s' "${token_patterns[*]}")

# Print one line per staged file that looks like a secret or is too large.
# Only what a commit adds: removing a secret is never a reason to stop it.
staged_findings_all() {
    local max_size="$MAX_FILE_SIZE"
    local paths=() blobs=() sizes=() meta file size i raw

    # Staged paths and their blob ids from one "git diff --raw" (records are
    # ":modes <old blob> <new blob> <status>" NUL path NUL), then every size from
    # one "git cat-file": two processes in all instead of two per file. The
    # listing goes through a file so that a failing git is noticed.
    raw=$(mktemp)
    if ! git_plain diff --cached --raw -z --no-abbrev --no-renames --diff-filter=ACMT > "$raw"; then
        rm -f "$raw"
        return 1
    fi
    while IFS= read -r -d '' meta && IFS= read -r -d '' file; do
        meta=${meta% *}
        blobs+=("${meta##* }")
        paths+=("$file")
    done < "$raw"
    rm -f "$raw"

    if [ "${#paths[@]}" -gt 0 ]; then
        while IFS= read -r size; do
            sizes+=("$size")
        done < <(printf '%s\n' "${blobs[@]}" | git cat-file --batch-check='%(objectsize)' 2>/dev/null)

        for i in "${!paths[@]}"; do
            file=${paths[$i]}
            if [[ "${file##*/}" =~ $SECRET_NAME && ! "${file##*/}" =~ $EXAMPLE_NAME ]]; then
                printf '%s\n' "secret-file: $(quote_path "$file")"
            fi
            # Not a number: an object git does not have, such as a submodule commit.
            size=${sizes[$i]:-0}
            case "$size" in *[!0-9]*) size=0 ;; esac
            if [ "$size" -gt "$max_size" ]; then
                printf '%s\n' "large-file: $(quote_path "$file") ($size bytes)"
            fi
        done
    fi

    # Token-like strings in added lines: "path<TAB>line", match with grep -E, report unique paths.
    # File headers only count outside hunks (an added "++ x" line reads "+++ x").
    # Streamed: with pipefail, a failing git diff still fails the pipeline.
    # Without NUL bytes, which would make GNU grep print nothing at all.
    scan_changes --cached --diff-filter=ACMRT | tr -d '\000' |
        awk "$AWK_HEADER_PATH"'
             /^diff --git / { in_hunk = 0; next }
             /^@@ / { in_hunk = 1; next }
             !in_hunk && /^\+\+\+ / { file = header_path($0); next }
             in_hunk && /^\+/ { print file "\t" substr($0, 2) }' |
        { grep -E -e "$TOKEN_PATTERN" || true; } |
        cut -f1 | awk '{ print "secret-content: " $0 }' || return 1

    gitleaks_findings
}

# Print one line per staged file that looks like a secret or is too large,
# each line once.
staged_findings() {
    staged_findings_all | awk '!seen[$0]++'
}

# awk function: on the header lines of a file diff, sets "named" to the old or
# new path of the file when it is named like a secret one.
# shellcheck disable=SC2016  # $0 is awk's
AWK_SECRET_NAME="$AWK_HEADER_PATH
BEGIN { secret_name = \"${SECRET_NAME//\\/\\\\}\"; example_name = \"${EXAMPLE_NAME//\\/\\\\}\" }"'
# The bytes of a path that Git may have printed quoted.
function git_unquote(p,   out, i, c, n) {
    if (substr(p, 1, 1) != "\"") return p
    out = ""
    for (i = 2; i < length(p); i++) {
        c = substr(p, i, 1)
        if (c != "\\") { out = out c; continue }
        c = substr(p, ++i, 1)
        if (c ~ /[0-7]/) { out = out sprintf("%c", c * 64 + substr(p, i + 1, 1) * 8 + substr(p, i + 2, 1)); i += 2 }
        else if (n = index("abtnvfr", c)) out = out substr("\a\b\t\n\v\f\r", n, 1)
        else out = out c
    }
    return out
}
function check_names(   path, base) {
    if (/^(---|\+\+\+) /) { path = $0; sub(/^--- "a\//, "--- \"b/", path); path = header_path(path) }
    else if (/^rename from /) path = substr($0, 13)
    else return
    base = git_unquote(path); sub(/^.*\//, "", base)
    if (base ~ secret_name && base !~ example_name) named = path
}'

# Usage: omit_secret_diffs <diff> [findings]
# Print the diff without the content of the files that hold a secret: it is
# meant for a model, often a remote one. Unlike the staging guard, every line
# counts, removed and unchanged ones too, and so does the old name of a file: a
# secret that a commit removes is often still valid. The reason is given in
# place of the content; the file's headers stay.
omit_secret_diffs() {
    local diff="$1" findings="${2:-}" lines
    # The numbers of the diff's lines that hold a secret: first the tokens.
    lines=$(
        printf '%s\n' "$diff" |
            awk '/^diff --git / { in_hunk = 0 }
                 /^@@ / { in_hunk = 1 }
                 # Without the sign of the line: "-sk-..." is not a word in "-sk-".
                 in_hunk { print NR "\t" substr($0, 2) }' |
            { grep -E -e "$TOKEN_PATTERN" || true; } | cut -f1 || exit 1
        # Lines of a secret file that show up in another one: a rename that
        # changed too much for Git to see it. Short lines say nothing.
        printf '%s\n' "$diff" | awk "$AWK_SECRET_NAME"'
            /^diff --git / { in_hunk = 0; named = "" }
            /^@@ / { in_hunk = 1; next }
            !in_hunk { check_names(); next }
            length($0) < 9 { next }
            named != "" { known[substr($0, 2)] = 1; next }
            { number[++count] = NR; text[count] = substr($0, 2) }
            END { for (i = 1; i <= count; i++) if (text[i] in known) print number[i] }' || exit 1
        gitleaks_diff_lines "$diff"
    ) || return 1
    # One stream: the flagged paths and lines, an empty line, then the diff.
    {
        printf '%s\n' "$findings" | sed -n 's/^secret-content: /path /p'
        [ -z "$lines" ] || printf '%s\n' "$lines" | sed 's/^/line /'
        printf '\n%s\n' "$diff"
    } | awk "$AWK_SECRET_NAME"'
        function flush_file(   i, why) {
            if (named != "") why = named " is named like a secret file"
            else if (added) why = "an added line looks like a secret"
            else if (removed) why = "a removed line looks like a secret"
            else if (unchanged) why = "an unchanged line looks like a secret"
            for (i = 1; i <= count && !(why != "" && held[i] ~ /^@@ /); i++) print held[i]
            if (i <= count) print "[... content omitted: " why "]"
            count = 0; in_hunk = 0; named = ""; added = removed = unchanged = 0
        }
        !in_diff && $0 == "" { in_diff = NR; next }
        !in_diff { if (/^path /) flagged[substr($0, 6)] = 1; else secret[substr($0, 6) + 0] = 1; next }
        /^diff --git / { flush_file() }
        /^@@ / { in_hunk = 1 }
        !in_hunk { check_names() }
        !in_hunk && /^\+\+\+ / { path = header_path($0); if (path in flagged) added = 1 }
        (NR - in_diff) in secret { if (/^\+/) added = 1; else if (/^-/) removed = 1; else unchanged = 1 }
        { held[++count] = $0 }
        END { flush_file() }'
}

# Usage: gitleaks_diff_lines <diff>
# The numbers of the lines of the diff where gitleaks sees a secret, when it is
# in use (see gitleaks_findings) and can read its input (since 8.19).
gitleaks_diff_lines() {
    [ "${GIT_PILOT_GITLEAKS:-1}" != 0 ] || return 0
    command -v gitleaks >/dev/null 2>&1 || return 0
    gitleaks stdin --help >/dev/null 2>&1 || return 0

    local report input
    report=$(mktemp)
    input=$(mktemp)
    printf '%s\n' "$1" > "$input"
    if run_with_timeout "$GITLEAKS_TIMEOUT" run_from_file "$input" gitleaks stdin --no-banner --redact \
            --log-level error --exit-code 0 --report-format json --report-path "$report" >/dev/null 2>&1; then
        sed -n 's/^[[:space:]]*"StartLine":[[:space:]]*\([0-9][0-9]*\),\{0,1\}$/\1/p' "$report"
    else
        log_warn "gitleaks did not read the diff; only the built-in secret patterns decided what is left out of it."
    fi
    rm -f "$report" "$input"
}

# Usage: run_from_file <file> <command>...
# Replace the current (sub)shell with the command, reading the file: a command
# started in the background would otherwise read nothing.
run_from_file() {
    local input="$1"
    shift
    exec "$@" < "$input"
}

# "secret-content: <path>" for each staged file that gitleaks flags, when it is
# installed and GIT_PILOT_GITLEAKS is not 0. It knows far more formats than the
# built-in patterns; without it, those are the only check.
gitleaks_findings() {
    [ "${GIT_PILOT_GITLEAKS:-1}" != 0 ] || return 0
    command -v gitleaks >/dev/null 2>&1 || return 0

    local report root scan=()
    report=$(mktemp)
    root=$(repo_root)
    # "gitleaks git" since 8.19, "gitleaks protect" before: pick one, so that a
    # failure is not paid twice.
    if gitleaks git --help >/dev/null 2>&1; then
        scan=(gitleaks git --staged "$root")
    else
        scan=(gitleaks protect --staged --source "$root")
    fi
    if run_with_timeout "$GITLEAKS_TIMEOUT" "${scan[@]}" --no-banner --redact --log-level error \
            --exit-code 0 --report-format json --report-path "$report" >/dev/null 2>&1; then
        # Report entries carry the path as '"File": "<JSON string>",' on a line of
        # their own; it is decoded, then printed quoted the way Git does.
        sed -n 's/^[[:space:]]*"File":[[:space:]]*"\(.*\)",\{0,1\}$/\1/p' "$report" |
            awk "$AWK_JSON_TO_GIT_PATH"'{ print "secret-content: " git_quote(json_decode($0)) }'
    else
        log_warn "gitleaks is installed but did not finish within ${GITLEAKS_TIMEOUT}s or failed (check its configuration); only the built-in secret patterns were checked."
    fi
    rm -f "$report"
}

# Usage: run_with_timeout <seconds> <command>...
# Run the command, stopping it after the given time (no coreutils timeout on macOS).
run_with_timeout() {
    local seconds="$1" pid start rc=0
    shift
    "$@" &
    pid=$!
    start=$SECONDS
    # Polled from here rather than watched by a second process: a watcher's
    # sleep could outlive a command that ends at once. Elapsed time is read
    # from the clock: counting turns of the loop drifts under load.
    while kill -0 "$pid" 2>/dev/null; do
        if [ $((SECONDS - start)) -ge "$seconds" ]; then
            kill "$pid" 2>/dev/null || true
            break
        fi
        sleep 0.02
    done
    wait "$pid" || rc=$?
    return "$rc"
}

# awk functions: json_decode turns the inside of a JSON string into its bytes,
# git_quote prints a path the way Git does (see quote_path). Run under LC_ALL=C.
AWK_JSON_TO_GIT_PATH='
function utf8(code) {
    if (code < 128) return sprintf("%c", code)
    if (code < 2048) return sprintf("%c%c", 192 + int(code / 64), 128 + code % 64)
    return sprintf("%c%c%c", 224 + int(code / 4096), 128 + int(code / 64) % 64, 128 + code % 64)
}
function json_decode(s,   out, i, c, n, hex) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c != "\\") { out = out c; continue }
        c = substr(s, ++i, 1)
        if (c == "n") out = out "\n"
        else if (c == "t") out = out "\t"
        else if (c == "r") out = out "\r"
        else if (c == "b") out = out "\b"
        else if (c == "f") out = out "\f"
        else if (c == "u") {
            hex = tolower(substr(s, i + 1, 4)); i += 4; n = 0
            for (c = 1; c <= 4; c++) n = n * 16 + index("0123456789abcdef", substr(hex, c, 1)) - 1
            out = out utf8(n)
        } else out = out c
    }
    return out
}
function git_quote(s,   out, i, c, code, quoted) {
    out = ""; quoted = 0
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1); code = ord[c]
        if (c == "\"" || c == "\\") { out = out "\\" c; quoted = 1 }
        else if (code == 7) { out = out "\\a"; quoted = 1 }
        else if (code == 8) { out = out "\\b"; quoted = 1 }
        else if (code == 9) { out = out "\\t"; quoted = 1 }
        else if (code == 10) { out = out "\\n"; quoted = 1 }
        else if (code == 11) { out = out "\\v"; quoted = 1 }
        else if (code == 12) { out = out "\\f"; quoted = 1 }
        else if (code == 13) { out = out "\\r"; quoted = 1 }
        else if (code < 32 || code == 127) { out = out sprintf("\\%03o", code); quoted = 1 }
        else out = out c
    }
    return quoted ? "\"" out "\"" : out
}
BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
'

# Print a "Conventions:" section describing the repository's commit style.
detect_conventions() {
    local tooling=() f root
    root=$(repo_root)
    for f in commitlint.config.js commitlint.config.cjs commitlint.config.mjs commitlint.config.ts \
             .commitlintrc .commitlintrc.json .commitlintrc.yml .commitlintrc.yaml .commitlintrc.js; do
        [ -f "$root/$f" ] && tooling+=("commitlint ($f)")
    done
    for f in .releaserc .releaserc.json .releaserc.yml .releaserc.yaml .releaserc.js release.config.js release.config.cjs; do
        [ -f "$root/$f" ] && tooling+=("semantic-release ($f)")
    done
    [ -f "$root/.czrc" ] && tooling+=("commitizen (.czrc)")
    [ -f "$root/.husky/commit-msg" ] && tooling+=("commit-msg hook (.husky/commit-msg)")
    if [ -f "$root/package.json" ]; then
        grep -q '"commitlint"' "$root/package.json" && tooling+=("commitlint (package.json)")
        grep -q '"release"[[:space:]]*:' "$root/package.json" && tooling+=("semantic-release (package.json)")
        grep -q '"commitizen"' "$root/package.json" && tooling+=("commitizen (package.json)")
    fi

    local subjects total conventional emoji types scopes
    subjects=$(git_plain log --no-merges --format='%s' -50 2>/dev/null || true)
    total=$(printf '%s' "$subjects" | grep -c '' || true)

    printf '%s\n' "Conventions:"
    if [ "${#tooling[@]}" -gt 0 ]; then
        printf '  Tooling: %s\n' "$(printf '%s, ' "${tooling[@]}" | sed 's/, $//')"
    else
        printf '  Tooling: none detected\n'
    fi

    local template
    template=$(git config --get commit.template 2>/dev/null || true)
    if [ -n "$template" ]; then
        printf '  Commit template: %s\n' "$template"
    fi

    if [ "$total" -gt 0 ]; then
        conventional=$(printf '%s\n' "$subjects" | grep -cE '^[a-z]+(\([^)]*\))?!?: ' || true)
        # Emoji by their UTF-8 lead bytes (U+1Fxxx, and the arrow, technical, symbol
        # and dingbat blocks), or a :shortcode:. Any non-ASCII byte would also
        # match accented and CJK letters.
        local emoji_lead=$'^(\xf0\x9f|\xe2[\x86\x87\x8c-\x8f\x96-\x9e\xac-\xaf]|:[a-z0-9_+-]+:)'
        emoji=$(printf '%s\n' "$subjects" | LC_ALL=C grep -cE "$emoji_lead" || true)
        printf '  Conventional Commits: %s/%s recent subjects\n' "$conventional" "$total"
        printf '  Leading emoji: %s/%s recent subjects\n' "$emoji" "$total"
        types=$(printf '%s\n' "$subjects" | sed -nE 's/^([a-z]+)(\([^)]*\))?!?: .*/\1/p' | sort | uniq -c | sort -rn | awk 'NR <= 6 { printf "%s%s (%s)", sep, $2, $1; sep = ", " }')
        [ -n "$types" ] && printf '  Types used: %s\n' "$types"
        scopes=$(printf '%s\n' "$subjects" | sed -nE 's/^[a-z]+\(([^)]+)\)!?: .*/\1/p' | sort | uniq -c | sort -rn | awk 'NR <= 6 { printf "%s%s (%s)", sep, $2, $1; sep = ", " }')
        [ -n "$scopes" ] && printf '  Scopes used: %s\n' "$scopes"
    fi
    return 0
}

# Resolve the default base ref for branch-context.
default_base() {
    local ref
    ref=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
    if [ -n "$ref" ]; then
        printf '%s\n' "$ref"
        return 0
    fi
    for ref in origin/main origin/master main master; do
        if git rev-parse --verify --quiet "$ref^{commit}" >/dev/null; then
            printf '%s\n' "$ref"
            return 0
        fi
    done
    return 1
}

# ==============================================================================
#  Commands
# ==============================================================================

cmd_commit_context() {
    local auto_stage=false
    while [ $# -gt 0 ]; do
        case "$1" in
            -a|--auto-stage) auto_stage=true; shift ;;
            *) die "Unknown option for commit-context: $1" ;;
        esac
    done

    require_no_conflicts

    if [ "$auto_stage" = true ]; then
        git add -A || die "git add failed."
        log_info "Staged all changes."
        # Again: only now does the diff show what the new files hold.
        require_no_conflicts
    fi

    # The diff shown to the agent keeps textconv (a readable view of binary
    # formats), but a failing filter must not end the command with git's code.
    local diff
    # Renames are always detected: a secret file renamed to an ordinary name
    # would otherwise look like a new file (see omit_secret_diffs).
    diff=$(git_plain diff --cached -M --no-color --no-ext-diff --src-prefix=a/ --dst-prefix=b/) ||
        diff=$(scan_diff --cached -M) ||
        die "git diff --cached failed (see git's message above)."
    # A merge resolved entirely to our side stages nothing, yet still needs its commit.
    local merging=false
    [ ! -f "$(git_dir)/MERGE_HEAD" ] || merging=true
    if [ -z "$diff" ] && [ "$merging" = false ]; then
        die "No staged changes found. Stage your changes first with 'git add' (or pass -a)."
    fi

    printf 'Branch: %s\n' "$(current_branch)"
    printf '\n%s\n' "Staged files:"
    git_plain diff --cached --name-status

    local findings
    findings=$(staged_findings) || die "Could not check the staged changes for secrets and large files."
    if [ -n "$findings" ]; then
        printf '\n%s\n' "Warnings (confirm with the user before committing):"
        printf '%s\n' "$findings" | sed 's/^/  /'
        log_warn "Some staged files look like secrets or large files; 'commit' refuses them without --allow-flagged."
    fi
    [ -z "$diff" ] || diff=$(omit_secret_diffs "$diff" "$findings") || die "Could not filter the diff."

    printf '\n'
    detect_conventions
    local recent
    recent=$(git_plain log --format='%s' -10 2>/dev/null || true)
    if [ -n "$recent" ]; then
        printf '\n%s\n%s\n' "Recent commit subjects (match their style):" "$recent"
    fi
    printf '\n%s\n' "Diff:"
    if [ -z "$diff" ]; then
        printf '%s\n' "(none: the merge in progress resolves to the current branch's content)"
        return 0
    fi
    # The stat is only shown with a truncated diff: skip the extra git call otherwise.
    local stat=""
    [ "${#diff}" -le "$DIFF_BUDGET" ] || stat=$(git_plain diff --cached --stat)
    truncate_diff "$diff" "$stat"
}

# Print "status<TAB>+added<TAB>-deleted<TAB>path" lines for a diff (extra args go to git diff).
diff_summary() {
    # git reports an unmerged file twice in the working tree diff ("U", then "M"
    # with the line counts): fold the counts into the "U" line.
    paste <(git_plain diff --name-status "$@" | cut -f1) <(git_plain diff --numstat "$@") |
        awk -F'\t' '
            NF {
                if (($4 in row) && status[row[$4]] == "U") { added[row[$4]] = $2; deleted[row[$4]] = $3; next }
                n++; row[$4] = n; status[n] = $1; added[n] = $2; deleted[n] = $3; path[n] = $4
            }
            END { for (i = 1; i <= n; i++) printf "  %s +%s -%s %s\n", status[i], added[i], deleted[i], path[i] }'
}

# Usage: file_sizes <root> <absolute path>...
# Print "  <bytes> <path relative to root>" for readable regular files, with one wc.
file_sizes() {
    local root="$1" size path
    shift
    { wc -c "$@" 2>/dev/null || true; } | while IFS= read -r path; do
        # "<padding><bytes> <path>": read would drop the spaces that end a path.
        path=${path#"${path%%[0-9]*}"}
        size=${path%% *}
        path=${path#* }
        [ "$path" = total ] || printf '  %s %s\n' "$size" "${path#"$root"/}"
    done
}

# Print "  <bytes> <path>" for each untracked file, reading sizes in batches of
# 200 files instead of starting a process per file.
untracked_summary() {
    local root file batch=() size
    root=$(repo_root)
    while IFS= read -r -d '' file; do
        if needs_quoting "$file"; then
            # Not batched: wc prints the name, and a newline in it would split the line.
            [ "${#batch[@]}" -eq 0 ] || file_sizes "$root" "${batch[@]}"
            batch=()
            size=-
            if [ -f "$root/$file" ] && [ -r "$root/$file" ]; then
                size=$(wc -c < "$root/$file" | tr -d ' ')
            fi
            printf '  %s %s\n' "$size" "$(quote_path "$file")"
        elif [ -f "$root/$file" ] && [ -r "$root/$file" ]; then
            batch+=("$root/$file")
            if [ "${#batch[@]}" -ge 200 ]; then
                file_sizes "$root" "${batch[@]}"
                batch=()
            fi
        else
            # No size to read: nested repository, dangling link, unreadable file.
            [ "${#batch[@]}" -eq 0 ] || file_sizes "$root" "${batch[@]}"
            batch=()
            printf '  - %s\n' "$file"
        fi
    done < <(git ls-files --others --exclude-standard --full-name -z -- ':/')
    [ "${#batch[@]}" -eq 0 ] || file_sizes "$root" "${batch[@]}"
}

cmd_status() {
    [ $# -eq 0 ] || die "status takes no arguments."

    local upstream counts
    printf 'Branch: %s\n' "$(current_branch)"
    upstream=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)
    if [ -n "$upstream" ]; then
        counts=$(git rev-list --left-right --count "HEAD...$upstream" 2>/dev/null || printf '0\t0')
        printf 'Upstream: %s (ahead %s, behind %s)\n' "$upstream" "$(printf '%s' "$counts" | cut -f1)" "$(printf '%s' "$counts" | cut -f2)"
    fi

    printf '\n%s\n' "Staged (status +added -deleted path):"
    diff_summary --cached

    printf '\n%s\n' "Unstaged (status +added -deleted path):"
    diff_summary

    printf '\n%s\n' "Untracked (bytes path):"
    untracked_summary

    local conflicts
    conflicts=$(conflicted_files)
    if [ -n "$conflicts" ]; then
        printf '\n%s\n' "Conflicted:"
        printf '%s\n' "$conflicts" | sed 's/^/  /'
    fi
}

# Usage: print_template <path from the root>
# Print a pull request template of the branch. Its text is meant for a model: a
# link is followed to a tracked file only, never out of the repository nor to a
# file it ignores, and a secret is left out as it is from the diff.
print_template() {
    local root path dir part parts linked=false target text why=""
    root=$(cd -P "$(repo_root)" && pwd -P)
    path=$root
    IFS=/ read -r -a parts <<<"$1"
    for part in "${parts[@]}"; do
        path=$path/$part
        [ ! -L "$path" ] || linked=true
    done
    if [ "$linked" = true ]; then
        # No "readlink -f" on older macOS. The caller saw a file: no endless loop.
        while :; do
            dir=$(cd -P "$(dirname "$path")" && pwd -P)
            path=$dir/${path##*/}
            [ -L "$path" ] || break
            target=$(readlink "$path")
            case "$target" in
                /*) path=$target ;;
                *) path=$dir/$target ;;
            esac
        done
        case "$path" in
            "$root"/*)
                git_path -C "$root" ls-files --error-unmatch -- "${path#"$root"/}" >/dev/null 2>&1 ||
                    why="it links to a file that Git does not track" ;;
            *) why="it links to a file outside the repository" ;;
        esac
    fi
    if [ -z "$why" ]; then
        text=$(cat "$path")
        if [[ "${path##*/}" =~ $SECRET_NAME && ! "${path##*/}" =~ $EXAMPLE_NAME ]]; then
            why="${path##*/} is named like a secret file"
        elif grep -qE -e "$TOKEN_PATTERN" <<<"$text"; then
            why="a line looks like a secret"
        fi
    fi
    if [ -n "$why" ]; then
        printf '%s\n' "[... content omitted: $why]"
    else
        printf '%s\n' "$text"
    fi
}

cmd_branch_context() {
    local base=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -b|--base)
                [ -n "${2:-}" ] || die "Option $1 requires a ref."
                base="$2"; shift 2 ;;
            *) die "Unknown option for branch-context: $1" ;;
        esac
    done

    if [ -z "$base" ]; then
        base=$(default_base) || die "Could not find a base branch. Pass --base <ref>."
    fi
    git rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "Unknown base ref: $base"

    local merge_base
    merge_base=$(git merge-base "$base" HEAD 2>/dev/null) || die "No common history between $base and HEAD."

    local commits
    commits=$(git_plain log --no-merges --reverse --format='- %h %s' "$merge_base..HEAD")
    [ -n "$commits" ] || die "No commits on this branch since $base."

    if ! git_plain diff --quiet || ! git_plain diff --cached --quiet; then
        log_warn "Uncommitted changes are not part of the branch context."
    fi
    if ! git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1; then
        log_warn "The branch has no upstream yet; push it before opening a pull request."
    fi

    printf 'Branch: %s\n' "$(current_branch)"
    printf 'Base: %s (merge base %s)\n' "$base" "$(git rev-parse --short "$merge_base")"

    printf '\n%s\n%s\n' "Commits (oldest first):" "$commits"

    # awk caps the output itself and reads git's output to the end: piping into
    # head would kill the pipeline (SIGPIPE under pipefail) on long bodies.
    local bodies
    bodies=$(git_plain log --no-merges --reverse --format='@@git-pilot@@%h %s%n%b' "$merge_base..HEAD" |
        awk 'function emit(line) { if (count++ < 80) print line }
             /^@@git-pilot@@/ { header = substr($0, 14); printed = 0; next }
             NF { if (!printed) { emit(header); printed = 1 } emit("  " $0) }
             END { if (count > 80) print "[... " count - 80 " more lines of commit bodies omitted]" }')
    if [ -n "$bodies" ]; then
        printf '\n%s\n%s\n' "Commit bodies:" "$bodies"
    fi

    local template="" f root
    root=$(repo_root)
    for f in .github/pull_request_template.md .github/PULL_REQUEST_TEMPLATE.md PULL_REQUEST_TEMPLATE.md \
             docs/pull_request_template.md .gitlab/merge_request_templates/Default.md; do
        if [ -f "$root/$f" ]; then
            template="$f"
            break
        fi
    done
    if [ -n "$template" ]; then
        printf '\n%s\n' "Pull request template ($template):"
        print_template "$template"
    fi

    printf '\n'
    detect_conventions

    local stat diff
    stat=$(git_plain diff --stat "$merge_base" HEAD)
    diff=$(git_plain diff -M --no-color --no-ext-diff --src-prefix=a/ --dst-prefix=b/ "$merge_base" HEAD)
    [ -z "$diff" ] || diff=$(omit_secret_diffs "$diff") || die "Could not filter the diff."
    printf '\n%s\n%s\n' "Diff stat:" "$stat"
    printf '\n%s\n' "Diff:"
    truncate_diff "$diff" ""
}

# Remote that branch $1 is pushed to: the branch's own pushRemote,
# remote.pushDefault, the branch's remote, "origin", or the only remote, in the
# order Git itself uses. Fails when there is no obvious choice.
default_push_remote() {
    local branch="$1" remote="" key
    for key in "branch.$branch.pushRemote" remote.pushDefault "branch.$branch.remote"; do
        remote=$(git config --get "$key" 2>/dev/null || true)
        [ -z "$remote" ] || break
    done
    if [ -z "$remote" ]; then
        if git config --get remote.origin.url >/dev/null 2>&1; then
            remote=origin
        else
            remote=$(git remote 2>/dev/null || true)
            case "$remote" in
                ''|*$'\n'*) return 1 ;;
            esac
        fi
    fi
    printf '%s\n' "$remote"
}

cmd_push() {
    [ $# -eq 0 ] || die "push takes no arguments: it pushes the current branch to its upstream."

    local args=() config=() branch remote target upstream first=false
    branch=$(git branch --show-current 2>/dev/null || true)
    [ -n "$branch" ] || die "Cannot push a detached HEAD: check out a branch first."

    # One refspec, always given, without force: a plain "git push" follows
    # remote.*.push, remote.*.mirror and push.default, which can force the push
    # or publish other branches. Full names: a tag could make a short one ambiguous.
    remote=$(default_push_remote "$branch") ||
        die "The branch has no upstream and there is no single remote to choose. Run 'git push -u <remote> $branch' once."
    target="refs/heads/$branch"
    upstream=$(git config --get-all "branch.$branch.merge" 2>/dev/null || true)
    if [ -z "$upstream" ]; then
        # A branch that was never pushed gets its upstream on the way.
        first=true
        args=(-u)
        log_info "No upstream yet: pushing to $remote and tracking $remote/$branch."
    elif [ "$upstream" != "$target" ] && [ "$remote" = "$(git config --get "branch.$branch.remote" 2>/dev/null || true)" ]; then
        # "git checkout -b topic origin/main" makes main the upstream of topic:
        # as in Git, only push.default says that pushing there is wanted.
        case "$(git config --get push.default 2>/dev/null || true)" in
            upstream|tracking) target=$upstream ;;
            current|matching) ;;
            *)
                upstream=${upstream#refs/heads/}
                # "." is this repository: the upstream is a local branch.
                [ "$remote" != . ] || die "Nothing pushed: the upstream of $branch is the local branch $upstream. Run 'git push -u <remote> $branch' once."
                die "Nothing pushed: the upstream of $branch is $remote/$upstream, which has another name. Run 'git push -u $remote $branch' to give it a branch of its own, or 'git push $remote $branch:$upstream' to push there."
                ;;
        esac
    fi
    args+=("$remote" "refs/heads/$branch:$target")
    if [ "$(git config --type=bool --get "remote.$remote.mirror" 2>/dev/null || true)" = true ]; then
        config=(-c "remote.$remote.mirror=false")
    fi

    log_info "Pushing..."
    if git ${config[@]+"${config[@]}"} push "${args[@]}" >&2; then
        log_success "Pushed!"
        return 0
    fi

    # Ask the remote again without sending anything: only a branch that is
    # behind its remote is worth a rebase. Anything else (authentication,
    # network, a hook or a protected branch refusing the push) is a plain error.
    # --no-verify: the pre-push hook already ran (and maybe failed) above.
    # Porcelain lines are "<flag><TAB><from>:<to><TAB><summary>".
    local verdict
    verdict=$(git ${config[@]+"${config[@]}"} push --dry-run --porcelain --no-verify "${args[@]}" 2>/dev/null || true)
    if printf '%s\n' "$verdict" | awk -F'\t' -v src="refs/heads/$branch:" '
        $1 == "!" && index($2, src) == 1 && $3 ~ /\[rejected\] \((fetch first|non-fast-forward)\)/ { found = 1 }
        END { exit !found }'; then
        # A first push to a branch that already exists remotely set no upstream,
        # and 'rebase start' needs one. Configured directly: a single-branch or
        # shallow clone has no remote-tracking ref to point at.
        if [ "$first" = true ]; then
            if ! git config "branch.$branch.remote" "$remote" ||
                ! git config "branch.$branch.merge" "refs/heads/$branch"; then
                die "Push rejected, and the upstream $remote/$branch could not be configured."
            fi
            # A single-branch clone only fetches its one branch, and older Git
            # (2.34) then fails 'git pull' with "no such ref was fetched": add
            # this branch to what the remote fetches, as 'git remote
            # set-branches --add' does.
            if ! git config --get-all "remote.$remote.fetch" 2>/dev/null | awk -v ref="refs/heads/$branch" '
                    { src = $0; sub(/^\+/, "", src); sub(/:.*/, "", src) }
                    src == "refs/heads/*" || src == ref { found = 1 } END { exit !found }'; then
                git remote set-branches --add "$remote" "$branch" ||
                    die "Push rejected, and $remote/$branch could not be added to the branches $remote fetches."
            fi
            # Best effort, for the remote-tracking ref (status, branch-context);
            # 'rebase start' fetches the branch itself.
            git fetch -q "$remote" "+refs/heads/$branch:refs/remotes/$remote/$branch" >/dev/null 2>&1 || true
            log_info "Now tracking $remote/$branch."
        fi
        log_error "Push rejected: the remote has commits you do not have. Run 'rebase start', then 'push' again."
        exit "$EXIT_PUSH_REJECTED"
    fi
    die "git push failed (see git's message above), and not because the current branch is behind its remote: a rebase will not help."
}

# Commit the staged changes with message $1, kept as it is: with
# commit.cleanup=strip, Git would drop the lines that start with "#" ("#12: ...").
create_commit() {
    printf '%s\n' "$1" | git commit --cleanup=whitespace -F - >&2 || die "git commit failed."
}

cmd_commit() {
    local message_file="" message="" have_message=false dry_run=false push=false allow_flagged=false
    while [ $# -gt 0 ]; do
        case "$1" in
            -F|--file)
                [ -n "${2:-}" ] || die "Option $1 requires a file path (or - for stdin)."
                message_file="$2"; have_message=true; shift 2 ;;
            -m|--message)
                [ $# -ge 2 ] || die "Option $1 requires a message."
                message="$2"; have_message=true; shift 2 ;;
            -d|--dry-run) dry_run=true; shift ;;
            -P|--push) push=true; shift ;;
            --allow-flagged) allow_flagged=true; shift ;;
            *) die "Unknown option for commit: $1" ;;
        esac
    done
    [ "$have_message" = true ] || die "commit needs a message: -F <file>, -F - (stdin) or -m <message>."

    if [ -n "$message_file" ]; then
        if [ "$message_file" = "-" ]; then
            message=$(cat)
        else
            [ -f "$message_file" ] || die "Message file not found: $message_file"
            message=$(cat "$message_file")
        fi
    fi
    [ -n "$(printf '%s' "$message" | tr -d '[:space:]')" ] || die "Commit message is empty."
    if [ "$push" = true ] && [ -z "$(git branch --show-current 2>/dev/null || true)" ]; then
        die "Cannot push a detached HEAD: check out a branch first, or commit without --push."
    fi

    require_no_conflicts
    if git_plain diff --cached --quiet && [ ! -f "$(git_dir)/MERGE_HEAD" ]; then
        die "No staged changes found. Stage your changes first with 'git add'."
    fi

    local findings
    findings=$(staged_findings) || die "Could not check the staged changes for secrets and large files."
    if [ -n "$findings" ] && [ "$allow_flagged" != true ]; then
        log_error "Refusing to commit flagged files:"
        printf '%s\n' "$findings" | sed 's/^/  /' >&2
        log_warn "Unstage them, or pass --allow-flagged once the user has confirmed they are safe."
        exit "$EXIT_FLAGGED"
    fi

    if [ "$dry_run" = true ]; then
        printf '%s\n' "$message"
        log_info "Dry run — no commit created."
        return 0
    fi

    create_commit "$message"
    git rev-parse HEAD
    log_success "Committed!"

    if [ "$push" = true ]; then
        cmd_push
    fi
}

# ==============================================================================
#  Quick commit: git-pilot <type>
# ==============================================================================

QUICK_TYPES="feat fix docs style refactor perf test build ci chore revert"

# A quick commit type: a standard one, one listed in GIT_PILOT_TYPES, or one the
# repository's recent history already uses. Any other word stays an unknown
# command, so a typo never commits and pushes.
is_quick_type() {
    local type="$1" subjects
    case "$type" in
        ''|*[!a-z]*) return 1 ;;
    esac
    case " $QUICK_TYPES ${GIT_PILOT_TYPES:-} " in
        *" $type "*) return 0 ;;
    esac
    subjects=$(git_plain log --no-merges --format='%s' -200 2>/dev/null || true)
    # grep -c reads everything: with -q, an early exit could fail the pipe.
    [ "$(printf '%s\n' "$subjects" | grep -cE "^$type(\([^)]*\))?!?: " || true)" -gt 0 ]
}

# Usage: quick_message <type>
# A one-line Conventional Commit subject naming the staged files, e.g.
# "fix: update script.sh and SKILL.md" or "chore: update a.sh, b.sh and 4 more files".
quick_message() {
    local type="$1" status path kind verb="" name count=0 uncovered=0 i found
    # Up to three distinct base names, and how many staged files each one covers.
    local names=() covers=()
    while IFS= read -r -d '' status; do
        IFS= read -r -d '' path || break
        case "$status" in
            R*|C*) IFS= read -r -d '' path || break ;;
        esac
        count=$((count + 1))
        case "$status" in
            A*|C*) kind=add ;;
            D*) kind=remove ;;
            R*) kind=rename ;;
            *) kind=update ;;
        esac
        if [ -z "$verb" ]; then verb="$kind"; elif [ "$verb" != "$kind" ]; then verb=update; fi
        name="${path##*/}"
        found=false
        i=0
        while [ "$i" -lt "${#names[@]}" ]; do
            if [ "${names[i]}" = "$name" ]; then
                covers[i]=$((covers[i] + 1))
                found=true
                break
            fi
            i=$((i + 1))
        done
        if [ "$found" = false ]; then
            if [ "${#names[@]}" -lt 3 ]; then
                names+=("$name")
                covers+=(1)
            else
                uncovered=$((uncovered + 1))
            fi
        fi
    done < <(git_plain diff --cached --name-status -z -M)
    [ "$count" -gt 0 ] || return 1

    local plural=files
    [ "$count" -gt 1 ] || plural='file'
    local fallback="$type: $verb $count $plural" subject
    if [ "$uncovered" -eq 0 ]; then
        case "${#names[@]}" in
            1) subject="$type: $verb ${names[0]}" ;;
            2) subject="$type: $verb ${names[0]} and ${names[1]}" ;;
            *) subject="$type: $verb ${names[0]}, ${names[1]} and ${names[2]}" ;;
        esac
    else
        local more=$((count - covers[0] - covers[1]))
        subject="$type: $verb ${names[0]}, ${names[1]} and $more more files"
    fi
    # Long names (or names with control characters) give the plain count instead.
    if [ "${#subject}" -gt 72 ] || needs_quoting "$subject"; then
        subject="$fallback"
    fi
    printf '%s\n' "$subject"
}

# Usage: ai_message <type>
# A commit message written by the command in GIT_PILOT_AI_CMD (default: the
# Claude Code CLI), which reads the prompt on stdin and prints the message.
# Fails, with a warning, when the command is missing, fails, or answers with
# something that is not a Conventional Commit of the requested type.
ai_message() {
    local type="$1" cmd="${GIT_PILOT_AI_CMD:-}" context prompt reply
    if [ -z "$cmd" ]; then
        if ! command -v claude >/dev/null 2>&1; then
            log_warn "The 'claude' CLI is not installed (set GIT_PILOT_AI_CMD to use another command)."
            return 1
        fi
        # Unset Claude Code's session variables so it also runs from inside a session.
        # No tools: the prompt holds a diff, whose text must not be able to run anything.
        cmd='env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CLAUDE_CODE_SSE_PORT claude -p --model haiku --no-session-persistence --tools "" --strict-mcp-config'
    fi
    context=$(cmd_commit_context 2>/dev/null) || {
        log_warn "Could not read the staged changes for the model."
        return 1
    }

    log_info "Asking the model for a '$type' message..."
    # A here-string, not a pipe: a command that stops reading early (head,
    # grep -q) would SIGPIPE the writer and fail the pipeline under pipefail.
    prompt=$(
        cat <<EOF
Write the Git commit message for the staged changes below.
- Use the Conventional Commits format. The type MUST be '$type' (e.g. "$type: <description>"); add a scope only if the recent subjects use them.
- Subject: imperative mood, lowercase after the colon, no trailing period, at most 72 characters.
- Add a short body (after a blank line) only if the subject cannot say why the change was made.
- Output only the commit message: no code fences, no quotes, no explanation.

EOF
        printf '%s\n' "$context"
    )
    reply=$(sh -c "$cmd" <<<"$prompt") || {
        log_warn "The AI command failed: $cmd"
        return 1
    }
    # Drop code fences, trailing spaces and blank lines around the message.
    reply=$(printf '%s\n' "$reply" | awk '
        /^[[:space:]]*```/ { next }
        { sub(/[[:space:]]+$/, ""); line[++n] = $0 }
        END {
            s = 1; while (s <= n && line[s] == "") s++
            e = n; while (e >= s && line[e] == "") e--
            for (i = s; i <= e; i++) print line[i]
        }')
    if ! grep -qE "^$type(\([^)]*\))?!?: [^[:space:]]" <<<"${reply%%$'\n'*}"; then
        log_warn "The AI command did not answer with a '$type: ...' subject."
        return 1
    fi
    printf '%s\n' "$reply"
}

# Usage: cmd_quick <type> [--ai] [--dry-run] [--no-push] [--allow-flagged]
# Stage everything (unless something is already staged), commit with a
# Conventional Commit of the given type, then push.
cmd_quick() {
    local type="$1" ai=false dry_run=false push=true allow_flagged=false
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --ai) ai=true; shift ;;
            -d|--dry-run) dry_run=true; shift ;;
            --no-push) push=false; shift ;;
            --allow-flagged) allow_flagged=true; shift ;;
            *) die "Unknown option for $type: $1" ;;
        esac
    done

    require_no_conflicts
    [ ! -f "$(git_dir)/MERGE_HEAD" ] || die "A merge is in progress: finish it with 'commit'."
    ! rebase_in_progress || die "A rebase is in progress: finish it with 'rebase continue'."
    if [ "$push" = true ] && [ -z "$(git branch --show-current 2>/dev/null || true)" ]; then
        die "Cannot push a detached HEAD: check out a branch first, or pass --no-push."
    fi

    if git_plain diff --cached --quiet; then
        if [ "$dry_run" = true ]; then
            # Preview what 'git add -A' would stage, without touching the index
            # or storing any content: a secret must not stay in the repository.
            local scratch rc=0
            scratch=$(mktemp -d "${TMPDIR:-/tmp}/git-pilot-dry.XXXXXX") || die "Could not create a temporary directory."
            (
                trap 'rm -rf "$scratch"' EXIT
                # No index yet (nothing ever staged): git add creates one.
                cp "$(git rev-parse --git-path index)" "$scratch/index" 2>/dev/null || rm -f "$scratch/index"
                objects=$(cd "$(git rev-parse --git-path objects)" && pwd -P) || die "Could not find the object directory."
                mkdir "$scratch/objects" || die "Could not create a temporary directory."
                # Git reads the stored objects from there; quoted, as a path may hold a ":".
                objects=${objects//\\/\\\\}
                objects=\"${objects//\"/\\\"}\"
                export GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects${GIT_ALTERNATE_OBJECT_DIRECTORIES:+:$GIT_ALTERNATE_OBJECT_DIRECTORIES}"
                export GIT_OBJECT_DIRECTORY="$scratch/objects" GIT_INDEX_FILE="$scratch/index"
                git add -A || die "git add failed."
                require_no_conflicts
                cmd_quick_preview "$type" "$ai" "$allow_flagged"
            ) || rc=$?
            return "$rc"
        fi
        git add -A || die "git add failed."
        git_plain diff --cached --quiet && die "Nothing to commit: the working tree is clean."
        log_info "Staged all changes."
        # Again: only now does the diff show what the new files hold.
        require_no_conflicts
    else
        log_info "Committing the staged changes only."
    fi
    if [ "$dry_run" = true ]; then
        cmd_quick_preview "$type" "$ai" "$allow_flagged"
        return
    fi

    # The model takes seconds to answer: what is staged meanwhile was not checked.
    local message checked
    checked=$(git write-tree) || die "Could not read the staged changes."
    message=$(quick_commit_message "$type" "$ai" "$allow_flagged") || exit $?
    [ "$(git write-tree)" = "$checked" ] ||
        die "Nothing committed: the staged changes changed while the message was written. Run the command again."
    create_commit "$message"
    git rev-parse HEAD
    log_success "Committed: ${message%%$'\n'*}"

    if [ "$push" = true ]; then
        cmd_push
    fi
}

# Usage: quick_commit_message <type> <ai> <allow_flagged>
# Check the staged files, then print the message for them.
quick_commit_message() {
    local type="$1" ai="$2" allow_flagged="$3" findings
    findings=$(staged_findings) || die "Could not check the staged changes for secrets and large files."
    if [ -n "$findings" ] && [ "$allow_flagged" != true ]; then
        log_error "Refusing to commit flagged files:"
        printf '%s\n' "$findings" | sed 's/^/  /' >&2
        log_warn "Unstage them, or pass --allow-flagged once you have checked they are safe."
        exit "$EXIT_FLAGGED"
    fi
    if [ "$ai" = true ]; then
        ai_message "$type" && return 0
        log_warn "Falling back to a message built from the file names."
    fi
    quick_message "$type" || die "Nothing to commit: the working tree is clean."
}

# Print the message a quick commit would use, without committing.
cmd_quick_preview() {
    local message
    message=$(quick_commit_message "$@") || exit $?
    printf '%s\n' "$message"
    log_info "Dry run — no commit created."
}

cmd_conflicts() {
    [ $# -eq 0 ] || die "conflicts takes no arguments."
    conflicted_files
}

cmd_merge_context() {
    [ $# -eq 0 ] || die "merge-context takes no arguments."
    local files
    files=$(conflicted_files)
    if [ -n "$files" ]; then
        printf '%s\n%s\n\n' "Conflicted files:" "$files"
    else
        printf '%s\n\n' "Conflicted files: none"
    fi
    gather_merge_context
}

cmd_take() {
    local strategy="${1:-}"
    case "$strategy" in
        ours|theirs|both) shift ;;
        *) die "Usage: take <ours|theirs|both> <file>..." ;;
    esac
    [ $# -gt 0 ] || die "Usage: take <ours|theirs|both> <file>..."

    # Check every file before changing any: a file that is not in conflict
    # would otherwise be staged as it is and reported as resolved.
    # A refusal therefore leaves every file as it was.
    local args=("$@") files=() whole=() arg file i leftover="" name
    local by_hand="resolve it by hand, then run mark-resolved"
    for arg in "$@"; do
        resolve_path "$arg"
        file=$RESOLVED
        # A symbolic link in conflict is resolved as a whole, wherever it points.
        if [ -d "$file" ] && [ ! -L "$file" ]; then
            die "take resolves files, not directories: $arg"
        fi
        if ! is_unmerged "$file"; then
            [ -f "$file" ] || die "File not found: $arg"
            # Already staged but with markers left in it: only markers that a
            # resolution left behind count, not a committed file that documents them.
            [ -n "$leftover" ] || leftover=$(leftover_marker_files) ||
                die "Could not scan the changes for conflict markers."
            name=$(git_path ls-files --full-name -- "$file" 2>/dev/null || true)
            if [ -z "$name" ] || ! printf '%s\n' "$leftover" | GIT_PILOT_NAME="$name" awk '$0 == ENVIRON["GIT_PILOT_NAME"] { found = 1 } END { exit !found }'; then
                die "Not in conflict, nothing to resolve: $arg"
            fi
            ! has_nul "$file" ||
                die "$arg contains NUL bytes, which take cannot rewrite: $by_hand."
            [ "$(count_hunks "$file")" -gt 0 ] ||
                die "The conflict markers in $arg are incomplete or ambiguous: $by_hand."
            # The raw path (not Git's quoted form) to read the committed versions.
            IFS= read -r -d '' name < <(git_path ls-files -z --full-name -- "$file") || true
            ! committed_versions_may_have_markers "$name" ||
                die "$arg may have marker-shaped lines of its own (an example or a fixture), or a version that cannot be checked: $by_hand."
            whole+=(false)
        elif ! has_both_sides "$file" || [ ! -f "$file" ] || [ -L "$file" ] || ! file_has_markers "$file"; then
            # Deleted on one side, a symbolic link, binary, or otherwise without
            # markers to edit: one side's version is taken as a whole. Markers in
            # the file are then content (a fixture), not something to resolve.
            [ "$strategy" != both ] ||
                die "Cannot keep both sides of $arg: it has no conflict hunks (binary file, symbolic link, or deleted on one side). Resolve it manually."
            whole+=(true)
        else
            # Every marker-shaped line must be one Git wrote: an unterminated or
            # ambiguous hunk, or marker lines that are content (a documented
            # example in one of the versions), would make the rewrite drop lines.
            ! has_nul "$file" ||
                die "$arg contains NUL bytes, which take cannot rewrite: $by_hand."
            [ "$(count_hunks "$file")" -gt 0 ] ||
                die "The conflict markers in $arg are incomplete or ambiguous: $by_hand."
            ! stages_may_have_markers "$file" ||
                die "$arg may have marker-shaped lines of its own (an example or a fixture), or a version that cannot be checked: $by_hand."
            whole+=(false)
        fi
        files+=("$file")
    done

    for i in "${!files[@]}"; do
        file=${files[$i]}
        if [ "${whole[$i]}" = true ]; then
            take_whole_side "$strategy" "$file"
        else
            resolve_keep "$file" "$strategy" "$(final_newline_of_side "$file" "$strategy")"
            git_path add -- "$file" || die "Could not stage: ${args[$i]}"
        fi
        log_success "Resolved ($strategy): ${args[$i]}"
    done
}

cmd_mark_resolved() {
    [ $# -gt 0 ] || die "Usage: mark-resolved <file>..."
    local args=("$@") files=() arg file i failed=false
    for arg in "$@"; do
        resolve_path "$arg"
        file=$RESOLVED
        # A directory would be staged whole, without its files being checked.
        # A symbolic link is staged as a link, wherever it points.
        if [ -d "$file" ] && [ ! -L "$file" ]; then
            die "mark-resolved takes files, not directories: $arg"
        fi
        if [ -f "$file" ]; then
            if file_has_markers "$file"; then
                log_error "Conflict markers remain in: $arg"
                failed=true
            elif is_unmerged "$file" && grep -Eq '^=======[[:space:]]*$' < "$file"; then
                # Not refused: such a line is also a Markdown or reStructuredText heading underline.
                log_warn "A '=======' line remains in $arg: check that it is not a leftover conflict separator."
            fi
        fi
        files+=("$file")
    done
    [ "$failed" = false ] || exit "$EXIT_CONFLICTS"

    for i in "${!files[@]}"; do
        git_path add -A -- "${files[$i]}" || die "Could not stage: ${args[$i]}"
        log_success "Staged: ${args[$i]}"
    done
}

# The commit a stopped rebase is replaying, or nothing.
rebase_head() {
    git rev-parse --verify --quiet REBASE_HEAD 2>/dev/null || true
}

# After a rebase that ended well: rebase.autoStash puts the uncommitted changes
# back, and Git still exits 0 when they conflict with the new commits.
require_clean_autostash() {
    [ -n "$(unmerged_files)" ] || return 0
    log_error "The rebase is done, but your uncommitted changes (autostash) conflict with it:"
    unmerged_files | sed 's/^/  /' >&2
    log_info "Resolve them, then 'mark-resolved'. A copy is kept in 'git stash list'."
    exit "$EXIT_CONFLICTS"
}

# Usage: rebase_failure <message> [<commit that was being replayed>]
# After a failed rebase step: 3 when stopped on conflicts, 1 otherwise.
rebase_failure() {
    if rebase_in_progress && [ -n "$(unmerged_files)" ]; then
        log_warn "Rebase stopped on conflicts:"
        unmerged_files | sed 's/^/  /' >&2
        log_info "Resolve them, then run 'rebase continue' (or 'rebase abort')."
        exit "$EXIT_REBASE_STOPPED"
    fi
    # rerere.autoupdate stages a resolution recorded earlier: Git stops all the
    # same, with nothing left to resolve. A second stop on the same commit has
    # another cause (a hook, signing), which Git reported. A resolution that
    # keeps our side stages nothing: the index then remembers the conflict, and
    # Git left the message of the commit (it does not when it could not start).
    if rebase_in_progress && [ "$(git config --type=bool --get rerere.autoUpdate 2>/dev/null)" = true ] &&
        [ "$(rebase_head)" != "${2:-}" ] &&
        { ! git_plain diff --cached --quiet ||
            { [ -f "$(git_dir)/MERGE_MSG" ] && [ -n "$(git ls-files --resolve-undo ':/')" ]; }; }; then
        log_warn "Rebase stopped on conflicts that Git resolved from a recorded resolution (rerere)."
        log_info "Check 'git diff --cached', then run 'rebase continue' (or 'rebase abort')."
        exit "$EXIT_REBASE_STOPPED"
    fi
    die "$1"
}

cmd_rebase() {
    local sub="${1:-}"
    [ $# -le 1 ] || die "Usage: rebase <start|continue|abort>"
    case "$sub" in
        start)
            rebase_in_progress && die "A rebase is already in progress. Use 'rebase continue' or 'rebase abort'."
            log_info "Pulling with rebase..."
            if git pull --rebase >&2; then
                require_clean_autostash
                log_success "Rebase completed — no conflicts."
                return 0
            fi
            rebase_failure "git pull --rebase failed."
            ;;
        continue)
            rebase_in_progress || die "No rebase in progress."
            local remaining replayed
            remaining=$(conflicted_files)
            if [ -n "$remaining" ]; then
                log_error "Unresolved conflicts remain:"
                printf '%s\n' "$remaining" | sed 's/^/  /' >&2
                exit "$EXIT_REBASE_STOPPED"
            fi
            replayed=$(rebase_head)
            if GIT_EDITOR=true git rebase --continue >&2 && ! rebase_in_progress; then
                require_clean_autostash
                log_success "Rebase completed."
                return 0
            fi
            rebase_failure "git rebase --continue failed." "$replayed"
            ;;
        abort)
            rebase_in_progress || die "No rebase in progress."
            git rebase --abort >&2 || die "git rebase --abort failed."
            log_success "Rebase aborted."
            ;;
        *)
            die "Usage: rebase <start|continue|abort>"
            ;;
    esac
}

# ==============================================================================
#  Main
# ==============================================================================

main() {
    local command="${1:-}"
    [ $# -gt 0 ] && shift

    case "$command" in
        -v|--version) printf 'git-pilot v%s\n' "$VERSION"; return 0 ;;
        -h|--help|help) print_usage; return 0 ;;
        "") print_usage >&2; exit "$EXIT_ERROR" ;;
    esac

    check_git_repo
    load_settings

    case "$command" in
        status)         cmd_status "$@" ;;
        commit-context) cmd_commit_context "$@" ;;
        branch-context) cmd_branch_context "$@" ;;
        commit)         cmd_commit "$@" ;;
        conflicts)      cmd_conflicts "$@" ;;
        merge-context)  cmd_merge_context "$@" ;;
        take)           cmd_take "$@" ;;
        mark-resolved)  cmd_mark_resolved "$@" ;;
        rebase)         cmd_rebase "$@" ;;
        push)           cmd_push "$@" ;;
        *)
            if is_quick_type "$command"; then
                cmd_quick "$command" "$@"
                return
            fi
            log_error "Unknown command: $command"
            case "$command" in
                *[!a-z]*) ;;
                *) log_warn "For a quick commit of type '$command', add it to GIT_PILOT_TYPES." ;;
            esac
            print_usage >&2
            exit "$EXIT_ERROR"
            ;;
    esac
}

main "$@"
