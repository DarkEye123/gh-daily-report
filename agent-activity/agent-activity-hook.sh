#!/bin/bash

# Agent hook (Claude Code, Codex) that stores one event row for each
# relevant tool call in a local SQLite database.
# Usage in the hook config: agent-activity-hook.sh --agent claude-code
# It must never block or fail the agent, so it always exits 0.

agent="unknown"
if [ "${1:-}" = "--agent" ] && [ -n "${2:-}" ]; then
    agent="$2"
fi

db_path="${AGENT_ACTIVITY_DB:-$HOME/.local/share/agent-activity/activity.db}"
max_output_chars=2048
relevant_command_pattern='(^|[^[:alnum:]_.-])(git|gh)([^[:alnum:]_-]|$)|api\.github\.com|api\.linear\.app'
dir_path_pattern="(\"[^\"]+\"|'[^']+'|[^[:space:];&|)}]+)"
cd_pattern="(^|[;&|({]|(^|[[:space:]])(then|do|else))[[:space:]]*(cd|pushd)[[:space:]]+(--[[:space:]]+)?${dir_path_pattern}"
git_dir_pattern="git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+-C[[:space:]]+${dir_path_pattern}"

# The log keeps commands and their output, so only the user can read it.
umask 077

command -v jq >/dev/null 2>&1 || exit 0
command -v sqlite3 >/dev/null 2>&1 || exit 0

payload=$(cat)
fields=$(printf '%s' "$payload" | jq -r '[.hook_event_name // "", .tool_name // "", .cwd // "", (.duration_ms // "" | tostring)] | join("\u001f")' 2>/dev/null) || exit 0
IFS=$'\x1f' read -r event tool cwd duration_ms <<< "$fields"

case "$event" in
    SessionStart) ;;
    PostToolUse | PostToolUseFailure)
        case "$tool" in
            Bash) ;;
            mcp__*) ;;
            *) exit 0 ;;
        esac
        ;;
    *) exit 0 ;;
esac

shell_command=""
if [ "$tool" = "Bash" ]; then
    shell_command=$(printf '%s' "$payload" | jq -r '.tool_input.command // ""' 2>/dev/null)
    printf '%s' "$shell_command" | grep -Eq "$relevant_command_pattern" || exit 0
fi

expand_path() {
    local path="$1" base="$2"
    path="${path#[\"\']}"
    path="${path%[\"\']}"
    case "$path" in
        "~") path="$HOME" ;;
        "~/"*) path="$HOME/${path#\~/}" ;;
    esac
    case "$path" in
        /*) printf '%s' "$path" ;;
        *) printf '%s' "$base/$path" ;;
    esac
}

# Blank heredoc bodies and replace the command separators inside quotes, so a
# commit message that contains "; cd /tmp" does not look like a `cd`.
mask_quoted_text() {
    awk '
    {
        line = $0
        if (heredoc != "") {
            trimmed = line
            sub(/^[ \t]+/, "", trimmed)
            if (trimmed == heredoc) heredoc = ""
            print ""
            next
        }
        out = (quote != "") ? "_" : ""
        n = length(line)
        for (i = 1; i <= n; i++) {
            c = substr(line, i, 1)
            if (quote == "") {
                if (c == "\\") { out = out c substr(line, i + 1, 1); i++; continue }
                if (c == "\047" || c == "\"") {
                    quote = c
                } else if (substr(line, i, 2) == "<<" && substr(line, i, 3) != "<<<") {
                    rest = substr(line, i + 2)
                    sub(/^-?[ \t]*/, "", rest)
                    if (match(rest, /^[\047"]?[A-Za-z_][A-Za-z0-9_]*/)) {
                        pending = substr(rest, RSTART, RLENGTH)
                        gsub(/[\047"]/, "", pending)
                    }
                }
            } else if (quote == "\"" && c == "\\") {
                out = out c substr(line, i + 1, 1); i++; continue
            } else if (c == quote) {
                quote = ""
            } else if (c ~ /[;&|(){}]/) {
                c = "_"
            }
            out = out c
        }
        print out
        if (pending != "") { heredoc = pending; pending = "" }
    }'
}

# Print every directory that the command works in, one for each line. The last
# line is the directory of its last step.
# Claude Code already reports a `cd` inside its working directories in `cwd`,
# but resets `cwd` after a `cd` outside them, and `git -C` never changes it.
# So an absolute `cd` and `git -C` move the directory, and a relative `cd`
# moves it only after an absolute `cd` in the same command. A step to a
# directory that does not exist is skipped.
resolve_command_dirs() {
    local dir="$cwd" has_absolute_cd=false match target next
    printf '%s\n' "$cwd"
    while IFS= read -r match; do
        [ -n "$match" ] || continue
        next=""
        case "$match" in
            git[[:space:]]*)
                target=$(printf '%s' "$match" | sed -E 's/^git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+-C[[:space:]]+//')
                next=$(expand_path "$target" "$dir")
                ;;
            *)
                target=$(printf '%s' "$match" | sed -E 's/^[;&|({[:space:]]*((then|do|else)[[:space:]]*)?(cd|pushd)[[:space:]]+(--[[:space:]]+)?//')
                case "$target" in
                    /* | "~"* | [\"\']/* | [\"\']"~"*)
                        next=$(expand_path "$target" "$dir")
                        has_absolute_cd=true
                        ;;
                    *)
                        if [ "$has_absolute_cd" = true ]; then
                            next=$(expand_path "$target" "$dir")
                        fi
                        ;;
                esac
                ;;
        esac
        if [ -n "$next" ] && next=$(cd "$next" 2>/dev/null && pwd); then
            case "$match" in
                git[[:space:]]*) ;;
                *) dir="$next" ;;
            esac
            printf '%s\n' "$next"
        fi
    done <<< "$(printf '%s\n' "$shell_command" | mask_quoted_text | grep -oE "${cd_pattern}|${git_dir_pattern}")"
}

remote_slug() {
    git -C "$1" config --get remote.origin.url 2>/dev/null \
        | sed -E 's#\.git$##; s#^.*[:/]([^/:]+/[^/:]+)$#\1#'
}

command_dirs="$cwd"
if [ -n "$shell_command" ]; then
    command_dirs=$(resolve_command_dirs)
fi
command_dir=$(printf '%s\n' "$command_dirs" | sed -n '$p')

repo_json="null"
if [ -n "$command_dir" ] && repo_lines=$(git -C "$command_dir" rev-parse --show-toplevel HEAD --abbrev-ref HEAD 2>/dev/null); then
    repo_root=$(printf '%s\n' "$repo_lines" | sed -n 1p)
    repo_head=$(printf '%s\n' "$repo_lines" | sed -n 2p)
    repo_branch=$(printf '%s\n' "$repo_lines" | sed -n 3p)
    repo_json=$(jq -cn --arg root "$repo_root" --arg branch "$repo_branch" \
        --arg head "$repo_head" --arg remote "$(remote_slug "$command_dir")" \
        '{remote: $remote, branch: $branch, head: $head, root: $root} | with_entries(select(.value != ""))')
fi

# One command can commit on a branch and then leave it, or work in several
# repositories. So record, for each repository of the command, its current
# branch and the local branches whose tip commit is newer than the command.
touched_window_seconds=300
case "$duration_ms" in
    '' | *[!0-9]*) ;;
    *) touched_window_seconds=$((duration_ms / 1000 + 60)) ;;
esac
touched_since=$(( $(date +%s) - touched_window_seconds ))
touched_lines=""
seen_roots="|"
while IFS= read -r touched_dir; do
    [ -n "$touched_dir" ] || continue
    touched_root=$(git -C "$touched_dir" rev-parse --show-toplevel 2>/dev/null) || continue
    case "$seen_roots" in *"|${touched_root}|"*) continue ;; esac
    seen_roots="${seen_roots}${touched_root}|"
    touched_remote=$(remote_slug "$touched_root")
    [ -n "$touched_remote" ] || continue
    touched_branches=$(
        git -C "$touched_root" rev-parse --abbrev-ref HEAD 2>/dev/null
        git -C "$touched_root" for-each-ref --format='%(committerdate:raw) %(refname:short)' refs/heads 2>/dev/null \
            | awk -v since="$touched_since" '$1 >= since { print $3 }'
    )
    while IFS= read -r touched_branch; do
        [ -n "$touched_branch" ] && [ "$touched_branch" != "HEAD" ] || continue
        touched_lines="${touched_lines}${touched_remote}"$'\t'"${touched_branch}"$'\n'
    done <<< "$touched_branches"
done <<< "$command_dirs"
touched_json=$(printf '%s' "$touched_lines" | jq -R -s -c '
    split("\n") | map(select(length > 0) | split("\t") | {remote: .[0], branch: .[1]}) | unique
    | if length == 0 then null else . end')

line=$(printf '%s' "$payload" | jq -c \
    --arg agent "$agent" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg dir "$command_dir" \
    --argjson repo "$repo_json" \
    --argjson touched "$touched_json" \
    --argjson max "$max_output_chars" '
    def cut: if type == "string" and length > $max then .[0:$max] else . end;
    def is_long: type == "string" and length > $max;
    (.tool_response) as $response
    | {
        v: 1,
        ts: $ts,
        agent: $agent,
        event: .hook_event_name,
        session_id,
        agent_id,
        turn_id: (.prompt_id // .turn_id),
        tool_use_id,
        tool: .tool_name,
        cwd,
        dir: (if $dir != .cwd then $dir else null end),
        repo: $repo,
        touched: $touched,
        input: .tool_input,
        output: (
            if $response == null then null
            elif ($response | type) == "object" and ($response | has("stdout")) then
                {stdout: ($response.stdout | cut), stderr: ($response.stderr | cut),
                 truncated: (if ($response.stdout | is_long) or ($response.stderr | is_long) then true else null end)}
                | with_entries(select(.value != null and .value != ""))
            elif ($response | type) == "string" then
                {text: ($response | cut), truncated: (if ($response | is_long) then true else null end)}
                | with_entries(select(.value != null))
            else
                ($response | tojson) as $json
                | {json: ($json | cut), truncated: (if ($json | is_long) then true else null end)}
                | with_entries(select(.value != null))
            end),
        error: (.error | cut),
        duration_ms
    }
    | with_entries(select(.value != null))' 2>/dev/null) || exit 0

# The columns are generated from `raw`, so the insert has one value. A SQL
# string literal needs only its single quotes doubled. Use sed: the bash 3.2
# `${line//...}` replacement takes many seconds on a 1 MB line.
sql_line=$(printf '%s' "$line" | sed "s/'/''/g")
mkdir -p "$(dirname "$db_path")" 2>/dev/null || exit 0
printf '%s' "PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY,
    raw TEXT NOT NULL CHECK (json_valid(raw)),
    ts TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.ts')) VIRTUAL,
    agent TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.agent')) VIRTUAL,
    event TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.event')) VIRTUAL,
    session_id TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.session_id')) VIRTUAL,
    tool TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.tool')) VIRTUAL,
    repo TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.repo.remote')) VIRTUAL,
    branch TEXT GENERATED ALWAYS AS (json_extract(raw, '\$.repo.branch')) VIRTUAL
);
CREATE INDEX IF NOT EXISTS events_ts ON events (ts);
INSERT INTO events (raw) VALUES ('$sql_line');" \
    | sqlite3 -cmd ".timeout 5000" "$db_path" >/dev/null 2>&1
exit 0
