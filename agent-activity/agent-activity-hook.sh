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
dir_change_pattern="(^|[;&|(])[[:space:]]*cd[[:space:]]+(\"[^\"]+\"|'[^']+'|[^[:space:];&|)]+)|git[[:space:]]+-C[[:space:]]+(\"[^\"]+\"|'[^']+'|[^[:space:];&|)]+)"

command -v jq >/dev/null 2>&1 || exit 0
command -v sqlite3 >/dev/null 2>&1 || exit 0

payload=$(cat)
fields=$(printf '%s' "$payload" | jq -r '[.hook_event_name // "", .tool_name // "", .cwd // ""] | join("\u001f")' 2>/dev/null) || exit 0
IFS=$'\x1f' read -r event tool cwd <<< "$fields"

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

# Claude Code already reports a `cd` inside its working directories in `cwd`,
# but resets `cwd` after a `cd` outside them, and `git -C` never changes it.
# So an absolute `cd` and `git -C` move the directory, and a relative `cd`
# moves it only after an absolute `cd` in the same command.
resolve_command_dir() {
    local dir="$cwd" has_absolute_cd=false match target
    while IFS= read -r match; do
        [ -n "$match" ] || continue
        case "$match" in
            git[[:space:]]*)
                target=$(printf '%s' "$match" | sed -E 's/^git[[:space:]]+-C[[:space:]]+//')
                dir=$(expand_path "$target" "$dir")
                ;;
            *)
                target=$(printf '%s' "$match" | sed -E 's/^[;&|([:space:]]*cd[[:space:]]+//')
                case "$target" in
                    /* | "~"* | [\"\']/* | [\"\']"~"*)
                        dir=$(expand_path "$target" "$dir")
                        has_absolute_cd=true
                        ;;
                    *)
                        if [ "$has_absolute_cd" = true ]; then
                            dir=$(expand_path "$target" "$dir")
                        fi
                        ;;
                esac
                ;;
        esac
    done <<< "$(printf '%s' "$shell_command" | grep -oE "$dir_change_pattern")"
    (cd "$dir" 2>/dev/null && pwd) || printf '%s' "$cwd"
}

command_dir="$cwd"
if [ -n "$shell_command" ]; then
    command_dir=$(resolve_command_dir)
fi

repo_json="null"
if [ -n "$command_dir" ] && repo_lines=$(git -C "$command_dir" rev-parse --show-toplevel HEAD --abbrev-ref HEAD 2>/dev/null); then
    repo_root=$(printf '%s\n' "$repo_lines" | sed -n 1p)
    repo_head=$(printf '%s\n' "$repo_lines" | sed -n 2p)
    repo_branch=$(printf '%s\n' "$repo_lines" | sed -n 3p)
    repo_remote=$(git -C "$command_dir" config --get remote.origin.url 2>/dev/null \
        | sed -E 's#\.git$##; s#^.*[:/]([^/:]+/[^/:]+)$#\1#')
    repo_json=$(jq -cn --arg root "$repo_root" --arg branch "$repo_branch" \
        --arg head "$repo_head" --arg remote "$repo_remote" \
        '{remote: $remote, branch: $branch, head: $head, root: $root} | with_entries(select(.value != ""))')
fi

line=$(printf '%s' "$payload" | jq -c \
    --arg agent "$agent" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg dir "$command_dir" \
    --argjson repo "$repo_json" \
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
# string literal needs only its single quotes doubled. Do this in a plain
# assignment: inside double quotes, bash 3.2 keeps the backslashes.
sql_line=${line//\'/\'\'}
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
