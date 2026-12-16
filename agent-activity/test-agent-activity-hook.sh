#!/bin/bash

# Tests for agent-activity-hook.sh with fake hook payloads and scratch git repos

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="${SCRIPT_DIR}/agent-activity-hook.sh"

TEST_TMP_DIR=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TEST_TMP_DIR"' EXIT
export AGENT_ACTIVITY_DB="${TEST_TMP_DIR}/db/activity.db"
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

WORK="${TEST_TMP_DIR}/work"
OUTSIDE="${TEST_TMP_DIR}/outside"
PLAIN="${TEST_TMP_DIR}/plain"

make_repo() {
    local dir="$1" branch="$2" remote="$3"
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m init
    git -C "$dir" checkout -q -b "$branch"
    git -C "$dir" remote add origin "$remote"
}

make_repo "$WORK" "feat/work-branch" "https://github.com/test/work.git"
make_repo "$OUTSIDE" "feat/outside-branch" "git@github.com:test/outside.git"
mkdir -p "$WORK/sub" "$PLAIN"
make_repo "$WORK/sub/sub" "feat/nested-branch" "https://github.com/test/nested.git"

run_test() {
    local test_name="$1"
    local test_function="$2"

    TESTS_RUN=$((TESTS_RUN + 1))
    echo -n "Running test: $test_name... "
    rm -rf "$(dirname "$AGENT_ACTIVITY_DB")"
    if (eval "$test_function" >/dev/null 2>&1); then
        echo -e "${GREEN}PASSED${NC}"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}FAILED${NC}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

bash_payload() {
    local cwd="$1" command="$2" response="${3:-}"
    [ -n "$response" ] || response='{"stdout":"ok","stderr":"","interrupted":false}'
    jq -cn --arg cwd "$cwd" --arg command "$command" --argjson response "$response" '{
        hook_event_name: "PostToolUse", session_id: "session-1", prompt_id: "prompt-1",
        tool_name: "Bash", tool_use_id: "tool-1", cwd: $cwd,
        tool_input: {command: $command}, tool_response: $response, duration_ms: 12
    }'
}

run_hook() {
    printf '%s' "$1" | "$HOOK" --agent "${2:-claude-code}"
}

log_lines() {
    if [ -f "$AGENT_ACTIVITY_DB" ]; then
        sqlite3 "$AGENT_ACTIVITY_DB" "SELECT count(*) FROM events"
    else
        echo 0
    fi
}

last_field() {
    sqlite3 "$AGENT_ACTIVITY_DB" "SELECT raw FROM events ORDER BY id DESC LIMIT 1" | jq -r "$1"
}

test_git_commit_is_logged_with_repo() {
    run_hook "$(bash_payload "$WORK" "git commit -m 'feat: thing [CHE-1]'" \
        '{"stdout":"[feat/work-branch abc1234] feat: thing [CHE-1]","stderr":"","interrupted":false}')"
    [ "$(log_lines)" = "1" ] &&
    [ "$(last_field .agent)" = "claude-code" ] &&
    [ "$(last_field .event)" = "PostToolUse" ] &&
    [ "$(last_field .turn_id)" = "prompt-1" ] &&
    [ "$(last_field .repo.remote)" = "test/work" ] &&
    [ "$(last_field .repo.branch)" = "feat/work-branch" ] &&
    [ "$(last_field .repo.head)" = "$(git -C "$WORK" rev-parse HEAD)" ] &&
    [ "$(last_field .repo.root)" = "$WORK" ] &&
    [ "$(last_field .input.command)" = "git commit -m 'feat: thing [CHE-1]'" ] &&
    [ "$(last_field .output.stdout)" = "[feat/work-branch abc1234] feat: thing [CHE-1]" ] &&
    [ "$(last_field 'has("dir")')" = "false" ]
}

test_unrelated_bash_is_skipped() {
    run_hook "$(bash_payload "$WORK" "ls -la .github && cat .gitignore")"
    [ "$(log_lines)" = "0" ]
}

test_gh_and_api_commands_are_logged() {
    run_hook "$(bash_payload "$WORK" "gh pr create --title x --body y")"
    run_hook "$(bash_payload "$WORK" "curl -s https://api.github.com/graphql -d @q.json")"
    run_hook "$(bash_payload "$WORK" "curl -s https://api.linear.app/graphql -d @q.json")"
    run_hook "$(bash_payload "$WORK" "npm test && /usr/bin/git push")"
    [ "$(log_lines)" = "4" ]
}

test_absolute_cd_outside_sets_dir() {
    run_hook "$(bash_payload "$WORK" "cd $OUTSIDE && git status")"
    [ "$(last_field .dir)" = "$OUTSIDE" ] &&
    [ "$(last_field .repo.remote)" = "test/outside" ] &&
    [ "$(last_field .repo.branch)" = "feat/outside-branch" ]
}

test_quoted_and_home_cd_paths() {
    run_hook "$(bash_payload "$WORK" "cd \"$OUTSIDE\" && git status")"
    [ "$(last_field .dir)" = "$OUTSIDE" ] &&
    HOME="$TEST_TMP_DIR" run_hook "$(bash_payload "$WORK" "cd ~/outside && git log -1")" &&
    [ "$(last_field .dir)" = "$OUTSIDE" ]
}

test_relative_cd_trusts_reported_cwd() {
    run_hook "$(bash_payload "$WORK/sub" "cd sub && git status")"
    [ "$(last_field .cwd)" = "$WORK/sub" ] &&
    [ "$(last_field 'has("dir")')" = "false" ] &&
    [ "$(last_field .repo.branch)" = "feat/work-branch" ] &&
    run_hook "$(bash_payload "$WORK" "cd .. && git status")" &&
    [ "$(last_field 'has("dir")')" = "false" ] &&
    [ "$(last_field .repo.branch)" = "feat/work-branch" ]
}

test_relative_cd_after_absolute_cd() {
    mkdir -p "$OUTSIDE/nested"
    run_hook "$(bash_payload "$WORK" "cd $OUTSIDE && cd nested && git status")"
    [ "$(last_field .dir)" = "$OUTSIDE/nested" ] &&
    [ "$(last_field .repo.branch)" = "feat/outside-branch" ]
}

test_git_dash_c_sets_dir() {
    run_hook "$(bash_payload "$WORK" "git -C ../outside log -1")"
    [ "$(last_field .dir)" = "$OUTSIDE" ] &&
    [ "$(last_field .repo.remote)" = "test/outside" ]
}

test_cd_on_later_line_of_multiline_command() {
    run_hook "$(bash_payload "$WORK" "echo start
  cd $OUTSIDE
git status")"
    [ "$(last_field .dir)" = "$OUTSIDE" ]
}

test_missing_dir_falls_back_to_cwd() {
    run_hook "$(bash_payload "$WORK" "cd /does/not/exist && git status")"
    [ "$(last_field 'has("dir")')" = "false" ] &&
    [ "$(last_field .repo.branch)" = "feat/work-branch" ]
}

test_non_git_dir_has_no_repo() {
    run_hook "$(bash_payload "$PLAIN" "git status")"
    [ "$(log_lines)" = "1" ] &&
    [ "$(last_field 'has("repo")')" = "false" ]
}

test_long_output_is_cut() {
    local long_output
    long_output=$(printf 'x%.0s' $(seq 1 3000))
    run_hook "$(bash_payload "$WORK" "git log" \
        "$(jq -cn --arg out "$long_output" '{stdout: $out, stderr: "", interrupted: false}')")"
    [ "$(last_field '.output.stdout | length')" = "2048" ] &&
    [ "$(last_field .output.truncated)" = "true" ]
}

test_failure_event_keeps_error() {
    run_hook "$(jq -cn --arg cwd "$WORK" '{
        hook_event_name: "PostToolUseFailure", session_id: "session-1", tool_name: "Bash",
        tool_use_id: "tool-2", cwd: $cwd, tool_input: {command: "git push"},
        error: "Exit code 1", is_interrupt: false
    }')"
    [ "$(last_field .event)" = "PostToolUseFailure" ] &&
    [ "$(last_field .error)" = "Exit code 1" ] &&
    [ "$(last_field 'has("output")')" = "false" ]
}

test_session_start_is_logged() {
    run_hook "$(jq -cn --arg cwd "$WORK" '{hook_event_name: "SessionStart", session_id: "session-1", cwd: $cwd, source: "startup"}')"
    [ "$(last_field .event)" = "SessionStart" ] &&
    [ "$(last_field .repo.branch)" = "feat/work-branch" ]
}

test_mcp_tool_is_logged_as_json() {
    run_hook "$(jq -cn --arg cwd "$WORK" '{
        hook_event_name: "PostToolUse", session_id: "session-1", tool_name: "mcp__linear__save_comment",
        tool_use_id: "tool-3", cwd: $cwd, tool_input: {issueId: "CHE-1", body: "done"},
        tool_response: [{type: "text", text: "Comment created"}]
    }')"
    [ "$(last_field .tool)" = "mcp__linear__save_comment" ] &&
    [ "$(last_field .input.issueId)" = "CHE-1" ] &&
    [ "$(last_field '.output.json | fromjson | .[0].text')" = "Comment created" ]
}

test_codex_payload_shape() {
    run_hook "$(jq -cn --arg cwd "$WORK" '{
        hook_event_name: "PostToolUse", session_id: "session-2", turn_id: "turn-7",
        tool_name: "Bash", tool_use_id: "call-1", cwd: $cwd,
        tool_input: {command: "git push -u origin HEAD"}, tool_response: "pushed"
    }')" codex
    [ "$(last_field .agent)" = "codex" ] &&
    [ "$(last_field .turn_id)" = "turn-7" ] &&
    [ "$(last_field .output.text)" = "pushed" ]
}

test_columns_are_generated_from_raw() {
    run_hook "$(bash_payload "$WORK" "git status")"
    [ "$(sqlite3 "$AGENT_ACTIVITY_DB" "SELECT agent, event, session_id, tool, repo, branch FROM events")" = \
        "claude-code|PostToolUse|session-1|Bash|test/work|feat/work-branch" ] &&
    [ "$(sqlite3 "$AGENT_ACTIVITY_DB" "SELECT ts = json_extract(raw, '\$.ts') AND ts LIKE '20%Z' FROM events")" = "1" ]
}

test_quotes_and_newlines_are_stored_intact() {
    local command
    command=$(printf '%s\n%s' "git commit -m 'it''s \"quoted\"' -m 'back\\slash \$HOME'" "git log -1")
    run_hook "$(bash_payload "$WORK" "$command")"
    [ "$(last_field .input.command)" = "$command" ]
}

test_parallel_writes_keep_every_row() {
    local long_command i
    long_command="git commit -m '$(printf 'x%.0s' $(seq 1 12000))'"
    for i in $(seq 1 20); do
        jq -cn --arg cwd "$WORK" --arg command "$long_command" --arg id "tool-$i" '{
            hook_event_name: "PostToolUse", session_id: "session-1", tool_name: "Bash",
            tool_use_id: $id, cwd: $cwd, tool_input: {command: $command}, tool_response: {stdout: "ok"}
        }' | "$HOOK" --agent claude-code &
    done
    wait
    [ "$(log_lines)" = "20" ] &&
    [ "$(sqlite3 "$AGENT_ACTIVITY_DB" "SELECT count(DISTINCT json_extract(raw, '\$.tool_use_id')) FROM events WHERE length(json_extract(raw, '\$.input.command')) = ${#long_command}")" = "20" ]
}

has_touched() {
    [ "$(last_field "[.touched[]? | select(.remote == \"$1\" and .branch == \"$2\")] | length")" = "1" ]
}

test_branch_left_in_same_command_is_touched() {
    local command="git checkout -q -b feat/left && git commit -q --allow-empty -m left && git checkout -q feat/work-branch"
    (cd "$WORK" && eval "$command")
    run_hook "$(bash_payload "$WORK" "$command")"
    [ "$(last_field .repo.branch)" = "feat/work-branch" ] &&
    has_touched "test/work" "feat/left" &&
    has_touched "test/work" "feat/work-branch"
}

test_git_dash_c_in_two_repos_touches_both() {
    run_hook "$(bash_payload "$PLAIN" "git -C $WORK status && git -C $OUTSIDE status")"
    [ "$(last_field .repo.remote)" = "test/outside" ] &&
    has_touched "test/work" "feat/work-branch" &&
    has_touched "test/outside" "feat/outside-branch"
}

test_sibling_worktree_commit_is_touched() {
    git -C "$WORK" worktree add -q -b feat/sibling-wt "$TEST_TMP_DIR/work-wt"
    git -C "$TEST_TMP_DIR/work-wt" commit -q --allow-empty -m "worktree work"
    run_hook "$(bash_payload "$WORK" "cd ../work-wt && git commit -q --allow-empty -m 'worktree work'")"
    has_touched "test/work" "feat/sibling-wt"
}

test_cd_inside_quotes_and_heredoc_is_ignored() {
    run_hook "$(bash_payload "$WORK" "git commit -m 'fix: x; cd /tmp && rm y'")"
    [ "$(last_field 'has("dir")')" = "false" ] &&
    run_hook "$(bash_payload "$WORK" "git commit -m \"first line
cd /tmp\"")" &&
    [ "$(last_field 'has("dir")')" = "false" ] &&
    run_hook "$(bash_payload "$WORK" "git commit -F - <<'EOF'
feat: x
cd /tmp
EOF")" &&
    [ "$(last_field 'has("dir")')" = "false" ] &&
    [ "$(last_field .repo.branch)" = "feat/work-branch" ]
}

test_other_cd_forms_set_dir() {
    local command
    for command in \
        "git -c core.pager=cat -C $OUTSIDE log -1" \
        "if true; then cd $OUTSIDE; fi; git status" \
        "{ cd $OUTSIDE; git status; }" \
        "cd -- $OUTSIDE && git status" \
        "pushd $OUTSIDE && git status" \
        "cd $OUTSIDE && cd \"\$MISSING_DIR\" && git status"; do
        run_hook "$(bash_payload "$WORK" "$command")"
        if [ "$(last_field .dir)" != "$OUTSIDE" ]; then
            echo "Expected dir $OUTSIDE for: $command" >&2
            return 1
        fi
    done
}

test_database_is_private_to_the_user() {
    run_hook "$(bash_payload "$WORK" "git status")"
    ls -ld "$(dirname "$AGENT_ACTIVITY_DB")" | grep -q '^drwx------' &&
    ls -l "$AGENT_ACTIVITY_DB" | grep -q '^-rw-------'
}

test_other_tools_and_bad_input_are_ignored() {
    run_hook '{"hook_event_name":"PostToolUse","tool_name":"Read","cwd":"/","tool_input":{}}' &&
    run_hook 'not json' &&
    run_hook '' &&
    [ "$(log_lines)" = "0" ]
}

echo "Running agent-activity-hook tests"
echo "================================="
run_test "git commit is logged with repo" test_git_commit_is_logged_with_repo
run_test "unrelated Bash is skipped" test_unrelated_bash_is_skipped
run_test "gh and API commands are logged" test_gh_and_api_commands_are_logged
run_test "absolute cd outside sets dir" test_absolute_cd_outside_sets_dir
run_test "quoted and home cd paths" test_quoted_and_home_cd_paths
run_test "relative cd trusts reported cwd" test_relative_cd_trusts_reported_cwd
run_test "relative cd after absolute cd" test_relative_cd_after_absolute_cd
run_test "git -C sets dir" test_git_dash_c_sets_dir
run_test "cd on a later line of a multiline command" test_cd_on_later_line_of_multiline_command
run_test "missing dir falls back to cwd" test_missing_dir_falls_back_to_cwd
run_test "non-git dir has no repo" test_non_git_dir_has_no_repo
run_test "long output is cut" test_long_output_is_cut
run_test "failure event keeps error" test_failure_event_keeps_error
run_test "SessionStart is logged" test_session_start_is_logged
run_test "MCP tool is logged as JSON" test_mcp_tool_is_logged_as_json
run_test "Codex payload shape" test_codex_payload_shape
run_test "columns are generated from raw" test_columns_are_generated_from_raw
run_test "quotes and newlines are stored intact" test_quotes_and_newlines_are_stored_intact
run_test "parallel writes keep every row" test_parallel_writes_keep_every_row
run_test "branch left in the same command is touched" test_branch_left_in_same_command_is_touched
run_test "git -C in two repos touches both" test_git_dash_c_in_two_repos_touches_both
run_test "sibling worktree commit is touched" test_sibling_worktree_commit_is_touched
run_test "cd inside quotes and heredoc is ignored" test_cd_inside_quotes_and_heredoc_is_ignored
run_test "other cd forms set dir" test_other_cd_forms_set_dir
run_test "database is private to the user" test_database_is_private_to_the_user
run_test "other tools and bad input are ignored" test_other_tools_and_bad_input_are_ignored

echo "================================="
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
