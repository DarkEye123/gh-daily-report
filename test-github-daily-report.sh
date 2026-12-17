#!/bin/bash

# Test suite for GitHub Daily Report Generator
# This script tests the functionality with mocked GitHub API responses

set -e

# Colors for test output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Source directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/date-utils.sh"

# Keep tests independent of the developer's .env
export REPORT_ENV_FILE=/dev/null
export GITHUB_REPOS="test/repo"
export LINEAR_WORKSPACE="example"

# Create test fixtures in a temp dir (avoid polluting repo working tree)
TEST_TMP_DIR=$(mktemp -d)
TEST_DATA_DIR="${TEST_TMP_DIR}/test-data"
mkdir -p "$TEST_DATA_DIR"
trap 'rm -rf "$TEST_TMP_DIR"' EXIT

# Keep tests independent of the developer's agent activity database
export AGENT_ACTIVITY_DB="${TEST_TMP_DIR}/no-agent-activity.db"

# Keep tests independent of the developer's cached GitHub user
export GITHUB_USER_CACHE="${TEST_TMP_DIR}/github-user-cache/github-user"

# Function to run a test
run_test() {
    local test_name="$1"
    local test_function="$2"
    
    TESTS_RUN=$((TESTS_RUN + 1))
    echo -n "Running test: $test_name... "
    
    # Run test in subshell to prevent it from affecting global state
    if (eval "$test_function" >/dev/null 2>&1); then
        echo -e "${GREEN}PASSED${NC}"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}FAILED${NC}"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# Function to create mock gh command
setup_mock_gh() {
    # Create a temporary directory for our mock
    export MOCK_DIR=$(mktemp -d)
    export ORIGINAL_PATH="$PATH"
    export PATH="$MOCK_DIR:$PATH"
    
    # Create mock gh script
    cat > "$MOCK_DIR/gh" << 'EOF'
#!/bin/bash
# Mock gh command for testing

# Parse the command
if [ "$1" = "api" ] && [ "$2" = "user" ]; then
    if [ -n "$USER_CALLS_FILE" ]; then
        echo "$*" >> "$USER_CALLS_FILE"
    fi
    if [[ "$*" == *"@tsv"* ]]; then
        printf 'testuser\tTest User\n'
    elif [[ "$*" == *"--jq"* ]]; then
        if [[ "$*" == *".name"* ]]; then
            echo "Test User"
        else
            echo "testuser"
        fi
    else
        echo '{"login": "testuser", "name": "Test User"}'
    fi
    exit 0
fi

if [ "$1" = "search" ] && [ "$2" = "prs" ]; then
    # Return mock PR data based on the query
    if [[ "$*" == *"is:merged"* ]]; then
        cat "$TEST_DATA_DIR/merged-prs.json"
    elif [[ "$*" == *"reviewed-by:@me"* ]]; then
        cat "$TEST_DATA_DIR/reviewed-prs.json"
    elif [[ "$*" == *"author:@me"* ]] || [[ "$*" == *"--author @me"* ]]; then
        if [ -n "$AUTHORED_SEARCH_CALLS_FILE" ]; then
            echo "$*" >> "$AUTHORED_SEARCH_CALLS_FILE"
        fi
        if [[ "$*" == *"--repo test/repo-a"* ]] && [ -f "$TEST_DATA_DIR/authored-prs-repo-a.json" ]; then
            cat "$TEST_DATA_DIR/authored-prs-repo-a.json"
        elif [[ "$*" == *"--repo test/repo-b"* ]] && [ -f "$TEST_DATA_DIR/authored-prs-repo-b.json" ]; then
            cat "$TEST_DATA_DIR/authored-prs-repo-b.json"
        else
            cat "$TEST_DATA_DIR/authored-prs.json"
        fi
    else
        echo "[]"
    fi
    exit 0
fi

if [ "$1" = "api" ] && [ "$2" = "graphql" ]; then
    # Return appropriate mock data based on the query
    repo_name=""
    for arg in "$@"; do
        case "$arg" in
            name=*)
                repo_name="${arg#name=}"
                ;;
            branch=*)
                branch_slug="${arg#branch=refs/heads/}"
                branch_slug="${branch_slug//\//-}"
                ;;
        esac
    done

    if [[ "$*" == *"mergedBy"* ]]; then
        touch "$TEST_DATA_DIR/merged-searched"
        cat "$TEST_DATA_DIR/merged-pr-search-graphql.json"
    elif [[ "$*" == *".data.search.nodes"* ]]; then
        echo "[]"
    elif [[ "$*" == *"timelineItems"* ]]; then
        cat "$TEST_DATA_DIR/timeline-items.json"
    elif [[ "$*" == *"reviews(first: 100)"* ]]; then
        cat "$TEST_DATA_DIR/pr-reviews.json"
    elif [[ "$*" == *"type: ISSUE"* ]]; then
        cat "$TEST_DATA_DIR/comment-search.json"
    elif [[ "$*" == *"refs(refPrefix: \"refs/heads/\""* ]]; then
        touch "$TEST_DATA_DIR/branches-listed" "$TEST_DATA_DIR/branches-listed-${repo_name}"
        if [ -n "$repo_name" ] && [ -f "$TEST_DATA_DIR/branches-${repo_name}.json" ]; then
            cat "$TEST_DATA_DIR/branches-${repo_name}.json"
        else
            cat "$TEST_DATA_DIR/branches.json"
        fi
    elif [[ "$*" == *"history(first: 100"* ]]; then
        if [ -f "$TEST_DATA_DIR/slow-branch-${branch_slug}" ]; then
            sleep 1
        fi
        if [ -f "$TEST_DATA_DIR/fail-branch-${branch_slug}" ]; then
            exit 1
        elif [ -f "$TEST_DATA_DIR/commits-by-branch-ref-${branch_slug}.json" ]; then
            cat "$TEST_DATA_DIR/commits-by-branch-ref-${branch_slug}.json"
        elif [ -n "$repo_name" ] && [ -f "$TEST_DATA_DIR/commits-by-branch-${repo_name}.json" ]; then
            cat "$TEST_DATA_DIR/commits-by-branch-${repo_name}.json"
        else
            cat "$TEST_DATA_DIR/commits-by-branch.json"
        fi
    else
        echo '{"data": {}}'
    fi
    exit 0
fi

if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
    # Return mock PR view data
    pr_selector_slug="${3//\//-}"
    if [ -f "$TEST_DATA_DIR/pr-view-${pr_selector_slug}.json" ]; then
        cat "$TEST_DATA_DIR/pr-view-${pr_selector_slug}.json"
    elif [[ "$*" == *"--json number,title,url,headRefName,commits"* ]]; then
        cat "$TEST_DATA_DIR/merged-pr-view.json"
    elif [[ "$*" == *"-q"* ]]; then
        echo "feature/test-branch"
    else
        echo '{"headRefName": "feature/test-branch"}'
    fi
    exit 0
fi

# Default response
echo '[]'
EOF
    chmod +x "$MOCK_DIR/gh"

    cat > "$MOCK_DIR/pbcopy" << 'EOF'
#!/bin/bash
cat > "$TEST_DATA_DIR/clipboard.txt"
EOF
    chmod +x "$MOCK_DIR/pbcopy"

    cat > "$MOCK_DIR/curl" << 'EOF'
#!/bin/bash
if [ -n "$CURL_CALLS_FILE" ]; then
    echo "$*" >> "$CURL_CALLS_FILE"
fi
echo '{"data":{"issue":{"title":"Mock Linear issue"}}}'
EOF
    chmod +x "$MOCK_DIR/curl"
}

# Function to clean up mock
cleanup_mock_gh() {
    export PATH="$ORIGINAL_PATH"
    rm -rf "$MOCK_DIR"
}

# Test: Date parsing with Slovak format
test_slovak_date_format() {
    local result=$(parse_date "01-07-2025")
    [ "$result" = "2025-07-01" ]
}

# Test: Date parsing with today keyword
test_today_keyword() {
    local result=$(parse_date "today")
    local expected=$(date +%Y-%m-%d)
    [ "$result" = "$expected" ]
}

# Test: Date parsing with yesterday keyword (should return previous working day)
test_yesterday_keyword() {
    local result=$(parse_date "yesterday")
    local expected=$(get_previous_working_day)
    [ "$result" = "$expected" ]
}

# Test: Previous working day calculation for Monday
test_previous_working_day_monday() {
    # Test with a known Monday (2025-07-07)
    local result=$(get_previous_working_day "2025-07-07")
    [ "$result" = "2025-07-04" ]  # Should return Friday
}

# Test: Previous working day calculation for Tuesday
test_previous_working_day_tuesday() {
    # Test with a known Tuesday (2025-07-08)
    local result=$(get_previous_working_day "2025-07-08")
    [ "$result" = "2025-07-07" ]  # Should return Monday
}

# Test: Invalid date format
test_invalid_date_format() {
    local result=$(parse_date "invalid-date" 2>&1)
    [[ "$result" == *"Error: Invalid date format"* ]]
}

# Test: Friday date range expands to include weekend (full weekend available)
test_friday_includes_weekend_range() {
    local range
    range=$(get_report_date_range "2026-01-16" "2026-01-20") || return 1
    [ "$range" = "2026-01-16 2026-01-18" ]
}

# Test: Friday date range is capped to today (avoid future weekend days)
test_friday_range_capped_to_today() {
    local range
    range=$(get_report_date_range "2026-01-16" "2026-01-17") || return 1
    [ "$range" = "2026-01-16 2026-01-17" ]
}

# Test: Saturday expands to include Friday + Saturday (and not Sunday if it's in the future)
test_saturday_includes_friday_range_capped() {
    local range
    range=$(get_report_date_range "2026-01-17" "2026-01-17") || return 1
    [ "$range" = "2026-01-16 2026-01-17" ]
}

# Test: Sunday expands to include Friday + Saturday + Sunday
test_sunday_includes_full_weekend_range() {
    local range
    range=$(get_report_date_range "2026-01-18" "2026-01-18") || return 1
    [ "$range" = "2026-01-16 2026-01-18" ]
}

# Test: Non-Friday date stays single-day range
test_non_friday_single_day_range() {
    local range
    range=$(get_report_date_range "2026-01-15" "2026-01-20") || return 1
    [ "$range" = "2026-01-15 2026-01-15" ]
}

# Test: Friday in the future does not produce an invalid range
test_future_friday_does_not_reverse_range() {
    local range
    range=$(get_report_date_range "2026-01-23" "2026-01-17") || return 1
    [ "$range" = "2026-01-23 2026-01-23" ]
}

# Create mock data files
create_mock_data() {
    # Mock authored PRs
    cat > "$TEST_DATA_DIR/authored-prs.json" << 'EOF'
[
  {
    "number": 123,
    "title": "feat: add new feature",
    "url": "https://github.com/test/repo/pull/123",
    "repository": {"nameWithOwner": "test/repo"},
    "author": {"login": "testuser"},
    "headRefName": "feature/CHE-123-new-feature",
    "createdAt": "2025-07-01T10:00:00Z"
  },
  {
    "number": 124,
    "title": "fix: bug fix",
    "url": "https://github.com/test/repo/pull/124",
    "repository": {"nameWithOwner": "test/repo"},
    "author": {"login": "testuser"},
    "headRefName": "feature/main-task",
    "createdAt": "2025-07-01T11:00:00Z"
  }
]
EOF

    # Mock reviewed PRs (including duplicates that should be filtered)
    cat > "$TEST_DATA_DIR/reviewed-prs.json" << 'EOF'
[
  {
    "number": 123,
    "title": "feat: add new feature",
    "url": "https://github.com/test/repo/pull/123",
    "repository": {"nameWithOwner": "test/repo"},
    "author": {"login": "testuser"},
    "headRefName": "feature/CHE-123-new-feature"
  },
  {
    "number": 125,
    "title": "chore: update deps",
    "url": "https://github.com/test/repo/pull/125",
    "repository": {"nameWithOwner": "test/repo"},
    "author": {"login": "otheruser"},
    "headRefName": "chore/update-deps"
  }
]
EOF

    # Mock timeline items
    cat > "$TEST_DATA_DIR/timeline-items.json" << 'EOF'
{
  "data": {
    "repository": {
      "pullRequest": {
        "timelineItems": {
          "nodes": [
            {
              "__typename": "IssueComment",
              "author": {"login": "testuser"},
              "createdAt": "2025-07-01T12:00:00Z"
            }
          ]
        }
      }
    }
  }
}
EOF

    # Mock PR reviews
    cat > "$TEST_DATA_DIR/pr-reviews.json" << 'EOF'
{
  "data": {
    "repository": {
      "pullRequest": {
        "reviews": {
          "nodes": [
            {
              "author": {"login": "testuser"},
              "createdAt": "2025-07-01T13:00:00Z"
            }
          ]
        }
      }
    }
  }
}
EOF

    # Mock comment search response
    cat > "$TEST_DATA_DIR/comment-search.json" << 'EOF'
{
  "data": {
    "search": {
      "nodes": []
    }
  }
}
EOF

    # Mock branch listing response
    cat > "$TEST_DATA_DIR/branches.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": [
          {
            "name": "feature/main-task",
            "target": {
              "__typename": "Commit",
              "committedDate": "2025-07-01T15:00:00Z"
            }
          }
        ]
      }
    }
  }
}
EOF

    # Mock commits-by-branch response
    cat > "$TEST_DATA_DIR/commits-by-branch.json" << 'EOF'
{
  "data": {
    "repository": {
      "ref": {
        "name": "feature/main-task",
        "target": {
          "history": {
            "nodes": [
              {
                "oid": "abc123def456",
                "message": "feat: add new feature\n\nDetailed description",
                "author": {
                  "name": "Test User",
                  "email": "test@example.com",
                  "user": {"login": "testuser"}
                },
                "authoredDate": "2025-07-01T14:00:00Z",
                "associatedPullRequests": {
                  "nodes": [
                    {
                      "number": 123,
                      "title": "feat: add new feature",
                      "url": "https://github.com/test/repo/pull/123",
                      "headRefName": "feature/CHE-123-new-feature"
                    }
                  ]
                }
              },
              {
                "oid": "def789ghi012",
                "message": "fix: CHEV4-1961 locale subtask",
                "author": {
                  "name": "Test User",
                  "email": "test@example.com",
                  "user": {"login": "testuser"}
                },
                "authoredDate": "2025-07-01T15:00:00Z",
                "associatedPullRequests": {
                  "nodes": [
                    {
                      "number": 124,
                      "title": "fix: bug fix",
                      "url": "https://github.com/test/repo/pull/124",
                      "headRefName": "feature/main-task"
                    }
                  ]
                }
              },
              {
                "oid": "old456rebased",
                "message": "chore: rebased commit authored earlier",
                "author": {
                  "name": "Test User",
                  "email": "test@example.com",
                  "user": {"login": "testuser"}
                },
                "authoredDate": "2025-06-20T10:00:00Z",
                "associatedPullRequests": {"nodes": []}
              }
            ]
          }
        }
      }
    }
  }
}
EOF

    # Mock merged PR search response
    cat > "$TEST_DATA_DIR/merged-prs.json" << 'EOF'
[]
EOF

    # Mock merged PR GraphQL search response
    cat > "$TEST_DATA_DIR/merged-pr-search-graphql.json" << 'EOF'
{
  "data": {
    "search": {
      "nodes": []
    }
  }
}
EOF

    # Mock merged PR detail response
    cat > "$TEST_DATA_DIR/merged-pr-view.json" << 'EOF'
{
  "number": 0,
  "title": "",
  "url": "",
  "headRefName": "",
  "commits": []
}
EOF
}

# Test: Run script with deduplication
test_deduplication() {
    setup_mock_gh
    create_mock_data
    
    # Export test data dir for mock gh to find it
    export TEST_DATA_DIR
    
    # Run the script with a specific date
    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)
    
    cleanup_mock_gh
    
    # Check that PR #123 appears only once (in Pull Requests Created, not in Reviews)
    local count_123=$(echo "$output" | grep -c "PR #123" || true)
    
    # PR #123 should appear only in the Pull Requests Created section
    if [ "$count_123" -eq 1 ]; then
        return 0
    else
        echo "Expected PR #123 to appear once, but found $count_123 occurrences" >&2
        return 1
    fi
}

# Test: authored PR searches cover each configured repository and retain all states
test_authored_prs_are_collected_per_repository() {
    setup_mock_gh
    create_mock_data

    cat > "$TEST_DATA_DIR/authored-prs-repo-a.json" << 'EOF'
[
  {
    "number": 301,
    "title": "feat: merged work",
    "url": "https://github.com/test/repo-a/pull/301",
    "repository": {"nameWithOwner": "test/repo-a"},
    "author": {"login": "testuser"},
    "headRefName": "feature/merged",
    "createdAt": "2025-07-01T09:00:00Z",
    "state": "MERGED"
  }
]
EOF
    cat > "$TEST_DATA_DIR/authored-prs-repo-b.json" << 'EOF'
[
  {
    "number": 302,
    "title": "feat: open work",
    "url": "https://github.com/test/repo-b/pull/302",
    "repository": {"nameWithOwner": "test/repo-b"},
    "author": {"login": "testuser"},
    "headRefName": "feature/open",
    "createdAt": "2025-07-01T10:00:00Z",
    "state": "OPEN"
  }
]
EOF

    export TEST_DATA_DIR
    export GITHUB_REPOS="test/repo-a test/repo-b"
    export AUTHORED_SEARCH_CALLS_FILE="$TEST_DATA_DIR/authored-search-calls.txt"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)
    local search_calls=$(cat "$AUTHORED_SEARCH_CALLS_FILE")

    rm -f "$TEST_DATA_DIR/authored-prs-repo-a.json" "$TEST_DATA_DIR/authored-prs-repo-b.json"
    unset GITHUB_REPOS
    unset AUTHORED_SEARCH_CALLS_FILE
    cleanup_mock_gh

    if [[ "$output" == *"Pull Requests Created:"* ]] &&
       [[ "$output" == *"PR #301"* ]] &&
       [[ "$output" == *"PR #302"* ]] &&
       [[ "$search_calls" == *"--repo test/repo-a"* ]] &&
       [[ "$search_calls" == *"--repo test/repo-b"* ]] &&
       [[ "$search_calls" != *"--state"* ]]; then
        return 0
    else
        echo "Expected per-repository authored PR searches without a state filter" >&2
        return 1
    fi
}

# Test: Keep commit entry when it adds a different ticket than PR/branch context
test_commit_subtask_ticket_visible() {
    setup_mock_gh
    create_mock_data

    # Export test data dir for mock gh to find it
    export TEST_DATA_DIR

    # Run the script with a specific date
    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    # Commit message contains CHEV4-1961 even though PR/branch do not
    if [[ "$output" == *"CHEV4-1961"* ]]; then
        return 0
    else
        echo "Expected CHEV4-1961 from commit message to appear in report output" >&2
        return 1
    fi
}

# Test: Branch commits are filtered by author date, because a rebase moves the commit date
test_branch_commits_filtered_by_authored_date() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    if [[ "$output" == *"reviewed/commented, 2 commits"* ]]; then
        return 0
    else
        echo "Expected only commits authored on 2025-07-01 in report output" >&2
        return 1
    fi
}

# Mock branches feature/b1 to feature/b10. Branch feature/bN has one commit with ticket CHE-40N.
create_numbered_branch_mocks() {
    rm -f "$TEST_DATA_DIR"/fail-branch-feature-b* "$TEST_DATA_DIR"/slow-branch-feature-b* "$TEST_DATA_DIR"/branches-listed*
    local branch_nodes=""
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        branch_nodes+="{\"name\": \"feature/b${i}\", \"target\": {\"__typename\": \"Commit\", \"committedDate\": \"2025-07-01T15:00:00Z\"}},"
        cat > "$TEST_DATA_DIR/commits-by-branch-ref-feature-b${i}.json" << EOF
{"data": {"repository": {"ref": {"target": {"history": {"nodes": [
  {"oid": "parallel${i}", "message": "feat: CHE-40${i} parallel work",
   "author": {"name": "Test User", "user": {"login": "testuser"}},
   "authoredDate": "2025-07-01T14:00:00Z", "associatedPullRequests": {"nodes": []}}
]}}}}}}
EOF
    done
    echo "{\"data\": {\"repository\": {\"refs\": {\"pageInfo\": {\"hasNextPage\": false, \"endCursor\": null}, \"nodes\": [${branch_nodes%,}]}}}}" > "$TEST_DATA_DIR/branches.json"
}

# Test: Branch commits are fetched in parallel batches, and a failed branch fetch only skips that branch
test_parallel_branch_fetch_keeps_all_branches() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    touch "$TEST_DATA_DIR/fail-branch-feature-b5"
    touch "$TEST_DATA_DIR/slow-branch-feature-b10"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    local i
    for i in 1 2 3 4 6 7 8 9 10; do
        if [[ "$output" != *"[CHE-40${i}]("* ]]; then
            echo "Expected CHE-40${i} from branch feature/b${i} in report output" >&2
            return 1
        fi
    done
    if [[ "$output" == *"CHE-405]"* ]] || [[ "$output" != *"Failed to load commits for test/repo:feature/b5"* ]]; then
        echo "Expected the failed branch feature/b5 to be skipped with a warning" >&2
        return 1
    fi
}

# Create an agent activity database with the schema of the hook. Each argument is a
# "ts|repo|branch|touched" row. An empty repo gives a row without a repository.
# The optional touched part is a JSON array, as the hook writes it.
create_activity_db() {
    export AGENT_ACTIVITY_DB="${TEST_TMP_DIR}/agent-activity.db"
    rm -f "$AGENT_ACTIVITY_DB" "${AGENT_ACTIVITY_DB}-wal" "${AGENT_ACTIVITY_DB}-shm"
    echo '{"hook_event_name": "SessionStart", "session_id": "setup", "cwd": "/"}' \
        | "${SCRIPT_DIR}/agent-activity/agent-activity-hook.sh" --agent test
    sqlite3 "$AGENT_ACTIVITY_DB" "DELETE FROM events"

    local row ts repo branch touched raw
    for row in "$@"; do
        IFS='|' read -r ts repo branch touched <<< "$row"
        raw=$(jq -cn --arg ts "$ts" --arg repo "$repo" --arg branch "$branch" --argjson touched "${touched:-null}" '
            {v: 1, ts: $ts, agent: "test", event: "PostToolUse", tool: "Bash"}
            + (if $repo != "" then {repo: {remote: $repo, branch: $branch}} else {} end)
            + (if $touched != null then {touched: $touched} else {} end)')
        sqlite3 "$AGENT_ACTIVITY_DB" "INSERT INTO events (raw) VALUES ('$raw')"
    done
}

# Test: With agent activity in the report range, only the branches from the database are checked
test_activity_db_limits_branch_lookup() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    create_activity_db \
        "2025-07-01T09:00:00Z|test/repo|feature/b2" \
        "2025-07-01T10:00:00Z|Test/Repo|feature/b7" \
        "2025-06-30T22:30:00Z|test/repo|feature/b9" \
        "2025-07-01T11:00:00Z|other/repo|feature/b3" \
        "2025-06-20T10:00:00Z|test/repo|feature/b4" \
        "2025-07-01T12:00:00Z|test/repo|HEAD"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    if [ -f "$TEST_DATA_DIR/branches-listed" ]; then
        echo "Expected no GitHub branch listing when the activity database covers the range" >&2
        return 1
    fi
    if [[ "$output" != *"agent activity database for: test/repo."* ]]; then
        echo "Expected the report to say that it uses the agent activity database" >&2
        return 1
    fi
    local i
    for i in 2 7 9; do
        if [[ "$output" != *"[CHE-40${i}]("* ]]; then
            echo "Expected CHE-40${i} from database branch feature/b${i}" >&2
            return 1
        fi
    done
    for i in 1 3 4; do
        if [[ "$output" == *"[CHE-40${i}]("* ]]; then
            echo "Expected no CHE-40${i}: feature/b${i} is not a database branch of test/repo in the range" >&2
            return 1
        fi
    done
}

# Test: Without agent activity in the report range, the report scans all branches on GitHub
test_activity_db_without_range_events_scans_github() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    create_activity_db "2025-06-20T10:00:00Z|test/repo|feature/b2"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    [ -f "$TEST_DATA_DIR/branches-listed" ] &&
    [[ "$output" != *"agent activity database"* ]] &&
    [[ "$output" == *"[CHE-401]("* ]] &&
    [[ "$output" == *"[CHE-407]("* ]]
}

# Test: --github-scan scans all branches on GitHub even when the activity database covers the range
test_github_scan_flag_ignores_activity_db() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    create_activity_db "2025-07-01T09:00:00Z|test/repo|feature/b2"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" --github-scan "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    [ -f "$TEST_DATA_DIR/branches-listed" ] &&
    [[ "$output" != *"agent activity database"* ]] &&
    [[ "$output" == *"[CHE-401]("* ]]
}

# Test: A database with events only outside the configured repositories scans GitHub
test_activity_db_without_repo_events_scans_github() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    create_activity_db \
        "2025-07-01T09:00:00Z||" \
        "2025-07-01T10:00:00Z|other/repo|feature/b2"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    [ -f "$TEST_DATA_DIR/branches-listed" ] &&
    [[ "$output" != *"agent activity database"* ]] &&
    [[ "$output" == *"[CHE-401]("* ]] &&
    [[ "$output" == *"[CHE-409]("* ]]
}

# Test: The database is used for a repository with events, and the other repository is scanned
test_activity_db_decides_per_repository() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    create_activity_db "2025-07-01T09:00:00Z|test/repo-a|feature/b2"
    export GITHUB_REPOS="test/repo-a test/repo-b"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    [ ! -f "$TEST_DATA_DIR/branches-listed-repo-a" ] &&
    [ -f "$TEST_DATA_DIR/branches-listed-repo-b" ] &&
    [[ "$output" == *"agent activity database for: test/repo-a."* ]] &&
    [[ "$output" == *"[CHE-402]("* ]] &&
    [[ "$output" == *"[CHE-401]("* ]]
}

# Test: Branches that a command touched are checked, not only the branch of its last step
test_activity_db_reads_touched_branches() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    create_activity_db \
        '2025-07-01T09:00:00Z|test/repo|feature/b2|[{"remote": "test/repo", "branch": "feature/b3"}, {"remote": "test/repo", "branch": "feature/b2"}]' \
        '2025-07-01T10:00:00Z|other/repo|main|[{"remote": "Test/Repo", "branch": "feature/b6"}]'

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    [ ! -f "$TEST_DATA_DIR/branches-listed" ] &&
    [[ "$output" == *"[CHE-402]("* ]] &&
    [[ "$output" == *"[CHE-403]("* ]] &&
    [[ "$output" == *"[CHE-406]("* ]] &&
    [[ "$output" != *"[CHE-401]("* ]]
}

# Test: An unreadable activity database falls back to the GitHub scan
test_broken_activity_db_scans_github() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    create_numbered_branch_mocks
    export AGENT_ACTIVITY_DB="${TEST_TMP_DIR}/broken-activity.db"
    echo "not a database" > "$AGENT_ACTIVITY_DB"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    [ -f "$TEST_DATA_DIR/branches-listed" ] &&
    [[ "$output" == *"[CHE-401]("* ]]
}

# Test: A GitHub timeout page is retried, and a lasting timeout gives a short error without the HTML page
# Add one agent command with its output to the activity database of create_activity_db
add_activity_command_event() {
    local ts="$1" repo="$2" branch="$3" command="$4" stdout="$5"
    local raw
    raw=$(jq -cn --arg ts "$ts" --arg repo "$repo" --arg branch "$branch" --arg command "$command" --arg stdout "$stdout" '
        {v: 1, ts: $ts, agent: "test", event: "PostToolUse", tool: "Bash",
         repo: {remote: $repo, branch: $branch}, input: {command: $command}, output: {stdout: $stdout}}')
    sqlite3 "$AGENT_ACTIVITY_DB" "INSERT INTO events (raw) VALUES ('${raw//\'/\'\'}')"
}

write_created_pr_view() {
    local file_slug="$1" number="$2" repo="$3" branch="$4" created_at="$5"
    jq -n --argjson number "$number" --arg repo "$repo" --arg branch "$branch" --arg created_at "$created_at" '
        {number: $number, title: ("feat: work " + ($number | tostring)),
         url: ("https://github.com/" + $repo + "/pull/" + ($number | tostring)),
         headRefName: $branch, author: {login: "testuser"}, createdAt: $created_at}' \
        > "$TEST_DATA_DIR/pr-view-${file_slug}.json"
}

# Test: Created PRs come from `gh pr create` events of the activity database, without GitHub search
test_activity_db_reads_created_prs() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    rm -f "$TEST_DATA_DIR"/pr-view-*.json "$TEST_DATA_DIR/merged-searched"
    export AUTHORED_SEARCH_CALLS_FILE="$TEST_DATA_DIR/authored-search-calls.txt"
    : > "$AUTHORED_SEARCH_CALLS_FILE"
    create_activity_db
    add_activity_command_event "2025-07-01T09:00:00Z" "test/repo" "feature/CHE-501-url" \
        'gh pr create --title "feat: work 501" --body-file /tmp/body.md' \
        $'https://github.com/test/repo/pull/501\n'
    add_activity_command_event "2025-07-01T10:00:00Z" "test/repo" "main" \
        'gh pr create --head feature/CHE-502-cut --title "feat: work 502" 2>&1 | tail -2' \
        '  - See `gh event listen --help` for other event types.'
    add_activity_command_event "2025-07-01T11:00:00Z" "test/repo" "main" \
        'gh pr create --repo other/repo --title "feat: other"' \
        $'https://github.com/other/repo/pull/503\n'
    add_activity_command_event "2025-06-20T10:00:00Z" "test/repo" "feature/CHE-504-old-event" \
        'gh pr create --title "feat: work 504"' \
        $'https://github.com/test/repo/pull/504\n'
    add_activity_command_event "2025-07-01T12:00:00Z" "test/repo" "feature/CHE-505-old-pr" \
        'gh pr create --title "feat: work 505"' \
        'a pull request for branch "feature/CHE-505-old-pr" already exists'
    write_created_pr_view "501" 501 "test/repo" "feature/CHE-501-url" "2025-07-01T09:00:00Z"
    write_created_pr_view "feature-CHE-502-cut" 502 "test/repo" "feature/CHE-502-cut" "2025-07-01T10:00:00Z"
    write_created_pr_view "503" 503 "other/repo" "feature/CHE-503" "2025-07-01T11:00:00Z"
    write_created_pr_view "504" 504 "test/repo" "feature/CHE-504-old-event" "2025-07-01T08:00:00Z"
    write_created_pr_view "feature-CHE-505-old-pr" 505 "test/repo" "feature/CHE-505-old-pr" "2025-06-01T10:00:00Z"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)
    local search_calls=$(cat "$AUTHORED_SEARCH_CALLS_FILE")

    rm -f "$TEST_DATA_DIR"/pr-view-*.json
    unset AUTHORED_SEARCH_CALLS_FILE
    cleanup_mock_gh

    if [ -n "$search_calls" ]; then
        echo "Expected no GitHub search for created PRs in a repository with database events" >&2
        return 1
    fi
    if [[ "$output" != *"[CHE-501]("*"[PR #501]"* ]] || [[ "$output" != *"[CHE-502]("*"[PR #502]"* ]]; then
        echo "Expected PR #501 from the output URL and PR #502 from the --head branch" >&2
        return 1
    fi
    if [[ "$output" == *"PR #503"* ]] || [[ "$output" == *"PR #504"* ]] || [[ "$output" == *"PR #505"* ]]; then
        echo "Expected no PR of another repository, of an event out of range or created before the range" >&2
        return 1
    fi
}

# Test: Merged PRs come from `gh pr merge` events of the activity database, without GitHub search
test_activity_db_reads_merged_prs() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    rm -f "$TEST_DATA_DIR"/pr-view-*.json "$TEST_DATA_DIR/merged-searched"
    create_activity_db
    add_activity_command_event "2025-07-01T13:00:00Z" "test/repo" "main" \
        'cd /work/repo && gh pr merge 601 --squash 2>&1 | grep -v hint' ''
    add_activity_command_event "2025-07-01T14:00:00Z" "test/repo" "main" \
        'gh pr merge 602 --squash' ''
    local number merged_by ticket
    for number in 601 602; do
        merged_by="testuser"
        ticket="CHE-603"
        if [ "$number" = "602" ]; then
            merged_by="otheruser"
            ticket="CHE-604"
        fi
        jq -n --argjson number "$number" --arg merged_by "$merged_by" --arg ticket "$ticket" '
            {number: $number, title: "feat: merged work", url: ("https://github.com/test/repo/pull/" + ($number | tostring)),
             headRefName: ("feature/CHE-" + ($number | tostring) + "-merged"),
             mergedAt: "2025-07-01T13:00:00Z", mergedBy: {login: $merged_by},
             commits: [{oid: ("oid" + ($number | tostring)), messageHeadline: ("feat: " + $ticket + " subtask"), messageBody: "",
                        authoredDate: "2025-06-30T09:00:00Z",
                        authors: [{login: "testuser", name: "Test User", email: "test@example.com"}]}]}' \
            > "$TEST_DATA_DIR/pr-view-${number}.json"
    done

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)
    local has_searched_merged_prs=false
    [ -f "$TEST_DATA_DIR/merged-searched" ] && has_searched_merged_prs=true
    rm -f "$TEST_DATA_DIR"/pr-view-*.json "$TEST_DATA_DIR/merged-searched"

    cleanup_mock_gh

    if [ "$has_searched_merged_prs" = true ]; then
        echo "Expected no GitHub search for merged PRs in a repository with database events" >&2
        return 1
    fi
    if [[ "$output" != *"[CHE-601]("*"merged PR with 1 historical commits"*"[CHE-603]("* ]]; then
        echo "Expected the merged PR #601 with its subtask CHE-603" >&2
        return 1
    fi
    if [[ "$output" == *"CHE-602"* ]] || [[ "$output" == *"CHE-604"* ]]; then
        echo "Expected no PR that another user merged" >&2
        return 1
    fi
}

# Test: The GitHub user is loaded once and then read from the cache file
test_github_user_is_cached() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR
    export GITHUB_USER_CACHE="${TEST_DATA_DIR}/user-cache/github-user"
    export USER_CALLS_FILE="$TEST_DATA_DIR/user-calls.txt"
    rm -f "$GITHUB_USER_CACHE" "$USER_CALLS_FILE"

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" >/dev/null 2>&1 || true
    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)
    local user_calls=$(wc -l < "$USER_CALLS_FILE" | tr -d ' ')
    local cached_user=$(cat "$GITHUB_USER_CACHE")

    unset USER_CALLS_FILE
    cleanup_mock_gh

    [ "$user_calls" = "1" ] &&
    [ "$cached_user" = $'testuser\tTest User' ] &&
    [[ "$output" == *"Current user: testuser"* ]]
}

test_github_timeout_is_retried_without_html_dump() {
    setup_mock_gh
    create_mock_data
    export TEST_DATA_DIR

    mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
    cat > "$MOCK_DIR/gh" << 'EOF'
#!/bin/bash
if [[ "$*" == *"commenter:"* ]] && [ ! -f "$TEST_DATA_DIR/timeout-recovered" ]; then
    [ -f "$TEST_DATA_DIR/timeout-once" ] && touch "$TEST_DATA_DIR/timeout-recovered"
    echo '<!DOCTYPE html><p>We couldn'"'"'t respond to your request in time.</p>' >&2
    echo "gh: HTTP 504" >&2
    exit 1
fi
exec "$(dirname "$0")/gh-mock" "$@"
EOF
    chmod +x "$MOCK_DIR/gh"

    touch "$TEST_DATA_DIR/timeout-once"
    local recovered_status=0
    local recovered_output
    recovered_output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1) || recovered_status=$?

    rm -f "$TEST_DATA_DIR/timeout-once" "$TEST_DATA_DIR/timeout-recovered"
    local failed_status=0
    local failed_output
    failed_output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1) || failed_status=$?

    cleanup_mock_gh

    if [ "$recovered_status" -ne 0 ] || [[ "$recovered_output" != *"retrying"* ]] || [[ "$recovered_output" == *"DOCTYPE"* ]]; then
        echo "Expected one timeout to be retried and the report to finish" >&2
        return 1
    fi
    if [ "$failed_status" -eq 0 ] || [[ "$failed_output" == *"DOCTYPE"* ]] || \
       [[ "$failed_output" != *"GitHub request failed while searching commented PRs: GitHub did not respond. Try again later."* ]]; then
        echo "Expected a lasting timeout to stop the script with a short error" >&2
        return 1
    fi
}

# Test: Clipboard output links Linear ticket IDs by default, and --no-linear-links prints plain IDs
test_clipboard_linear_id_links() {
    setup_mock_gh
    create_mock_data

    export TEST_DATA_DIR
    export LINEAR_API_KEY="test-key"
    export CURL_CALLS_FILE="$TEST_DATA_DIR/curl-calls.txt"

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" >/dev/null 2>&1 || true
    local linked_clipboard=$(cat "$TEST_DATA_DIR/clipboard.txt")

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --no-linear-links >/dev/null 2>&1 || true
    local plain_clipboard=$(cat "$TEST_DATA_DIR/clipboard.txt")

    local missing_workspace_status=0
    local missing_workspace_output
    missing_workspace_output=$(LINEAR_WORKSPACE="" "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1) || missing_workspace_status=$?

    local plain_without_workspace_status=0
    LINEAR_WORKSPACE="" "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --no-linear-links >/dev/null 2>&1 || plain_without_workspace_status=$?

    unset LINEAR_API_KEY
    unset CURL_CALLS_FILE
    cleanup_mock_gh

    if [[ "$linked_clipboard" == *$'Pull Requests Created:\n• '* ]] &&
       [[ "$linked_clipboard" != *"###"* ]] &&
       [[ "$linked_clipboard" == *"• [CHEV4-1961](https://linear.app/example/issue/CHEV4-1961) - "* ]] &&
       [[ "$linked_clipboard" == *"[PR #"* ]] &&
       [[ "$plain_clipboard" == *"• CHEV4-1961 - "* ]] &&
       [[ "$plain_clipboard" != *"linear.app"* ]] &&
       [[ ! -e "$TEST_DATA_DIR/curl-calls.txt" ]] &&
       [ "$missing_workspace_status" -ne 0 ] &&
       [[ "$missing_workspace_output" == *"need LINEAR_WORKSPACE"* ]] &&
       [ "$plain_without_workspace_status" -eq 0 ]; then
        return 0
    else
        echo "Expected linked Linear IDs by default, plain IDs with --no-linear-links, and no API calls" >&2
        return 1
    fi
}

# Test: --linear-urls prints full Linear URLs and needs LINEAR_WORKSPACE
test_linear_urls_flag() {
    setup_mock_gh
    create_mock_data

    export TEST_DATA_DIR
    export LINEAR_API_KEY="test-key"
    export CURL_CALLS_FILE="$TEST_DATA_DIR/curl-calls.txt"

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --linear-urls >/dev/null 2>&1 || true
    local clipboard_content=$(cat "$TEST_DATA_DIR/clipboard.txt")

    local missing_workspace_status=0
    local missing_workspace_output
    missing_workspace_output=$(LINEAR_WORKSPACE="" "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --linear-urls 2>&1) || missing_workspace_status=$?

    unset LINEAR_API_KEY
    unset CURL_CALLS_FILE
    cleanup_mock_gh

    if [[ "$clipboard_content" == *"• https://linear.app/example/issue/CHEV4-1961 - "* ]] &&
       [[ "$clipboard_content" != *"[CHEV4-"* ]] &&
       [[ ! -e "$TEST_DATA_DIR/curl-calls.txt" ]] &&
       [ "$missing_workspace_status" -ne 0 ] &&
       [[ "$missing_workspace_output" == *"need LINEAR_WORKSPACE"* ]]; then
        return 0
    else
        echo "Expected --linear-urls to print full Linear URLs without API calls and to need LINEAR_WORKSPACE" >&2
        return 1
    fi
}

# Test: --resolve-linear wins over --linear-urls, and --linear-urls wins over --no-linear-links
test_linear_flag_precedence() {
    setup_mock_gh
    create_mock_data

    export TEST_DATA_DIR
    export LINEAR_API_KEY="test-key"

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --no-linear-links --linear-urls >/dev/null 2>&1 || true
    local urls_clipboard=$(cat "$TEST_DATA_DIR/clipboard.txt")

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --no-linear-links --linear-urls --resolve-linear >/dev/null 2>&1 || true
    local resolved_clipboard=$(cat "$TEST_DATA_DIR/clipboard.txt")

    unset LINEAR_API_KEY
    cleanup_mock_gh

    if [[ "$urls_clipboard" == *"• https://linear.app/example/issue/CHEV4-1961 - "* ]] &&
       [[ "$resolved_clipboard" == *"[CHEV4-1961: Mock Linear issue](https://linear.app/example/issue/CHEV4-1961)"* ]]; then
        return 0
    else
        echo "Expected --resolve-linear over --linear-urls over --no-linear-links" >&2
        return 1
    fi
}

test_linear_ticket_link_includes_title() {
    setup_mock_gh
    create_mock_data

    export TEST_DATA_DIR
    export LINEAR_API_KEY="test-key"

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --resolve-linear >/dev/null 2>&1 || true
    local clipboard_content=$(cat "$TEST_DATA_DIR/clipboard.txt")

    unset LINEAR_API_KEY
    cleanup_mock_gh

    [[ "$clipboard_content" == *"[CHEV4-1961: Mock Linear issue](https://linear.app/example/issue/CHEV4-1961)"* ]]
}

# Test: Single-repository reports omit the redundant repository slug
test_single_repository_branch_summary_omits_repository_slug() {
    setup_mock_gh
    create_mock_data

    export TEST_DATA_DIR
    export GITHUB_REPOS="test/repo"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    unset GITHUB_REPOS
    cleanup_mock_gh

    if [[ "$output" == *"development on \`feature/main-task\`"* ]] &&
       [[ "$output" != *"\`repo\`"* ]]; then
        return 0
    else
        echo "Expected single-repository branch summary to omit repository slug" >&2
        return 1
    fi
}

# Test: Same branch names across repositories remain separate summaries
test_same_branch_name_kept_separate_per_repo() {
    setup_mock_gh
    create_mock_data

    cat > "$TEST_DATA_DIR/authored-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/reviewed-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/branches-repo-a.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": [
          {
            "name": "main",
            "target": {
              "__typename": "Commit",
              "committedDate": "2025-07-01T10:00:00Z"
            }
          }
        ]
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/branches-repo-b.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": [
          {
            "name": "main",
            "target": {
              "__typename": "Commit",
              "committedDate": "2025-07-01T11:00:00Z"
            }
          }
        ]
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/commits-by-branch-repo-a.json" << 'EOF'
{
  "data": {
    "repository": {
      "ref": {
        "name": "main",
        "target": {
          "history": {
            "nodes": [
              {
                "oid": "repoa111",
                "message": "chore: repo-a maintenance",
                "author": {
                  "name": "Test User",
                  "email": "test@example.com",
                  "user": {"login": "testuser"}
                },
                "authoredDate": "2025-07-01T10:00:00Z",
                "associatedPullRequests": {
                  "nodes": []
                }
              }
            ]
          }
        }
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/commits-by-branch-repo-b.json" << 'EOF'
{
  "data": {
    "repository": {
      "ref": {
        "name": "main",
        "target": {
          "history": {
            "nodes": [
              {
                "oid": "repob222",
                "message": "chore: repo-b maintenance",
                "author": {
                  "name": "Test User",
                  "email": "test@example.com",
                  "user": {"login": "testuser"}
                },
                "authoredDate": "2025-07-01T11:00:00Z",
                "associatedPullRequests": {
                  "nodes": []
                }
              }
            ]
          }
        }
      }
    }
  }
}
EOF

    export TEST_DATA_DIR
    export GITHUB_REPOS="test/repo-a test/repo-b"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    unset GITHUB_REPOS
    cleanup_mock_gh

    if [[ "$output" == *"Development in \`repo-a\` on \`main\`"* ]] &&
       [[ "$output" == *"Development in \`repo-b\` on \`main\`"* ]]; then
        return 0
    else
        echo "Expected separate main-branch summaries for repo-a and repo-b" >&2
        return 1
    fi
}

# Test: Seen branch deduplication is repository-aware
test_pr_seen_branch_does_not_hide_other_repo_branch() {
    setup_mock_gh
    create_mock_data

    cat > "$TEST_DATA_DIR/authored-prs.json" << 'EOF'
[
  {
    "number": 201,
    "title": "docs: update repo-a main",
    "url": "https://github.com/test/repo-a/pull/201",
    "repository": {"nameWithOwner": "test/repo-a"},
    "author": {"login": "testuser"},
    "headRefName": "main",
    "createdAt": "2025-07-01T09:00:00Z"
  }
]
EOF
    cat > "$TEST_DATA_DIR/reviewed-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/branches-repo-a.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": []
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/branches-repo-b.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": [
          {
            "name": "main",
            "target": {
              "__typename": "Commit",
              "committedDate": "2025-07-01T11:00:00Z"
            }
          }
        ]
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/commits-by-branch-repo-b.json" << 'EOF'
{
  "data": {
    "repository": {
      "ref": {
        "name": "main",
        "target": {
          "history": {
            "nodes": [
              {
                "oid": "repob333",
                "message": "chore: repo-b follow-up",
                "author": {
                  "name": "Test User",
                  "email": "test@example.com",
                  "user": {"login": "testuser"}
                },
                "authoredDate": "2025-07-01T11:00:00Z",
                "associatedPullRequests": {
                  "nodes": []
                }
              }
            ]
          }
        }
      }
    }
  }
}
EOF

    export TEST_DATA_DIR
    export GITHUB_REPOS="test/repo-a test/repo-b"

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    unset GITHUB_REPOS
    cleanup_mock_gh

    if [[ "$output" == *"[PR #201: docs: update repo-a main](https://github.com/test/repo-a/pull/201)"* ]] &&
       [[ "$output" == *"Development in \`repo-b\` on \`main\`"* ]]; then
        return 0
    else
        echo "Expected repo-b main commit summary to remain visible after repo-a main PR" >&2
        return 1
    fi
}

# Test: Include merged PR commit tickets even when branch commit lookup has no matches
test_merged_pr_commit_fallback_includes_subtasks() {
    setup_mock_gh
    create_mock_data

    # Ensure regular daily commit scan is empty.
    cat > "$TEST_DATA_DIR/authored-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/reviewed-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/branches.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": []
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/commits-by-branch.json" << 'EOF'
{
  "data": {
    "repository": {
      "ref": {
        "name": "develop",
        "target": {
          "history": {
            "nodes": []
          }
        }
      }
    }
  }
}
EOF

    # Provide merged PR data with historical commits that still represent resolved tasks.
    cat > "$TEST_DATA_DIR/merged-pr-search-graphql.json" << 'EOF'
{
  "data": {
    "search": {
      "nodes": [
        {
          "number": 300,
          "title": "feat: merged work",
          "url": "https://github.com/test/repo/pull/300",
          "repository": {"nameWithOwner": "test/repo"},
          "author": {"login": "testuser"},
          "headRefName": "feature/CHE-300-main",
          "mergedBy": {"login": "testuser"}
        }
      ]
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/merged-pr-view.json" << 'EOF'
{
  "number": 300,
  "title": "feat: merged work",
  "url": "https://github.com/test/repo/pull/300",
  "headRefName": "feature/CHE-300-main",
  "commits": [
    {
      "oid": "aaa111",
      "messageHeadline": "feat: CHE-301 first subtask",
      "messageBody": "",
      "authoredDate": "2025-06-30T09:00:00Z",
      "authors": [
        {
          "login": "testuser",
          "name": "Test User",
          "email": "test@example.com"
        }
      ]
    },
    {
      "oid": "bbb222",
      "messageHeadline": "fix: CHE-302 second subtask",
      "messageBody": "",
      "authoredDate": "2025-06-30T10:00:00Z",
      "authors": [
        {
          "login": "testuser",
          "name": "Test User",
          "email": "test@example.com"
        }
      ]
    }
  ]
}
EOF

    export TEST_DATA_DIR

    unset LINEAR_API_KEY
    local output=$("${SCRIPT_DIR}/github-daily-report.sh" --resolve-linear "2025-07-01" 2>&1 || true)
    local resolved_clipboard=$(cat "$TEST_DATA_DIR/clipboard.txt")
    local expected_related=$'  related:\n    ◦ [CHE-301](https://linear.app/example/issue/CHE-301)\n    ◦ [CHE-302](https://linear.app/example/issue/CHE-302)'

    local raw_output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --no-linear-links 2>&1 || true)
    local raw_clipboard=$(cat "$TEST_DATA_DIR/clipboard.txt")
    local expected_raw_related=$'  related:\n    ◦ CHE-301\n    ◦ CHE-302'

    cleanup_mock_gh

    if [[ "$output" == *"[CHE-300](https://linear.app/example/issue/CHE-300)"* && "$output" == *"$expected_related"* && "$output" == *"merged PR with 2 historical commits"* && "$output" == *"0 commits, 1 merged PR resolutions"* ]] &&
       [[ "$resolved_clipboard" == *"$expected_related"* ]] &&
       [[ "$raw_output" == *"$expected_raw_related"* ]] &&
       [[ "$raw_clipboard" == *"$expected_raw_related"* ]]; then
        return 0
    else
        echo "Expected merged PR fallback to include related ticket bullets in terminal and clipboard output, and merged-PR summary text" >&2
        return 1
    fi
}

# Test: Include merged PRs you merged even when authored by someone else
test_merged_by_user_includes_foreign_authored_pr() {
    setup_mock_gh
    create_mock_data

    cat > "$TEST_DATA_DIR/authored-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/reviewed-prs.json" << 'EOF'
[]
EOF
    cat > "$TEST_DATA_DIR/branches.json" << 'EOF'
{
  "data": {
    "repository": {
      "refs": {
        "pageInfo": {
          "hasNextPage": false,
          "endCursor": null
        },
        "nodes": []
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/commits-by-branch.json" << 'EOF'
{
  "data": {
    "repository": {
      "ref": {
        "name": "develop",
        "target": {
          "history": {
            "nodes": []
          }
        }
      }
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/merged-pr-search-graphql.json" << 'EOF'
{
  "data": {
    "search": {
      "nodes": [
        {
          "number": 3277,
          "title": "fix: close the widget on resume",
          "url": "https://github.com/test/repo/pull/3277",
          "repository": {"nameWithOwner": "test/repo"},
          "author": {"login": "otheruser"},
          "headRefName": "fix-widget-closing",
          "mergedBy": {"login": "testuser"}
        }
      ]
    }
  }
}
EOF
    cat > "$TEST_DATA_DIR/merged-pr-view.json" << 'EOF'
{
  "number": 3277,
  "title": "fix: close the widget on resume",
  "url": "https://github.com/test/repo/pull/3277",
  "headRefName": "fix-widget-closing",
  "commits": [
    {
      "oid": "91b7f44",
      "messageHeadline": "making QA happy again",
      "messageBody": "",
      "authoredDate": "2025-07-01T09:00:00Z",
      "authors": [
        {
          "login": "testuser",
          "name": "Test User",
          "email": "test@example.com"
        }
      ]
    }
  ]
}
EOF

    export TEST_DATA_DIR

    local output=$("${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" 2>&1 || true)

    cleanup_mock_gh

    if [[ "$output" == *"fix-widget-closing"* && "$output" == *"PR #3277"* && "$output" == *"0 commits, 1 merged PR resolutions"* ]]; then
        return 0
    else
        echo "Expected merged-by fallback to include PR #3277 from a different author" >&2
        return 1
    fi
}

# Test: Empty date defaults to previous working day
test_empty_date_default() {
    local current_day=$(date +%A)
    local expected_date=$(get_previous_working_day)
    
    # Create a minimal test script to check date parsing
    local test_script=$(mktemp)
    cat > "$test_script" << 'EOF'
#!/bin/bash
source "lib/date-utils.sh"
DATE=$(parse_date "")
echo "$DATE"
EOF
    chmod +x "$test_script"
    
    local result=$(cd "$SCRIPT_DIR" && "$test_script")
    rm -f "$test_script"
    
    [ "$result" = "$expected_date" ]
}

# Test: --full uses GITHUB_REPOS_FULL and --repos overrides both lists
test_repository_selection() {
    setup_mock_gh
    create_mock_data

    export TEST_DATA_DIR
    export GITHUB_REPOS_FULL="test/full-a test/full-b"
    export AUTHORED_SEARCH_CALLS_FILE="$TEST_DATA_DIR/repo-selection-calls.txt"

    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" >/dev/null 2>&1 || true
    local default_calls=$(cat "$AUTHORED_SEARCH_CALLS_FILE"); rm -f "$AUTHORED_SEARCH_CALLS_FILE"
    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --full >/dev/null 2>&1 || true
    local full_calls=$(cat "$AUTHORED_SEARCH_CALLS_FILE"); rm -f "$AUTHORED_SEARCH_CALLS_FILE"
    "${SCRIPT_DIR}/github-daily-report.sh" "2025-07-01" --full --repos="test/cli" >/dev/null 2>&1 || true
    local cli_calls=$(cat "$AUTHORED_SEARCH_CALLS_FILE")

    cleanup_mock_gh

    [[ "$default_calls" == *"--repo test/repo "* && "$default_calls" != *"full-a"* ]] &&
    [[ "$full_calls" == *"--repo test/full-a "* && "$full_calls" == *"--repo test/full-b "* && "$full_calls" != *"test/repo "* ]] &&
    [[ "$cli_calls" == *"--repo test/cli "* && "$cli_calls" != *"full-a"* ]]
}

# Main test execution
echo -e "${BLUE}Running GitHub Daily Report Tests${NC}"
echo "================================="

# Date utility tests
run_test "Slovak date format parsing" test_slovak_date_format
run_test "Today keyword parsing" test_today_keyword
run_test "Yesterday keyword parsing" test_yesterday_keyword
run_test "Previous working day - Monday" test_previous_working_day_monday
run_test "Previous working day - Tuesday" test_previous_working_day_tuesday
run_test "Invalid date format handling" test_invalid_date_format
run_test "Friday expands to weekend range" test_friday_includes_weekend_range
run_test "Friday range capped to today" test_friday_range_capped_to_today
run_test "Saturday includes Friday (capped)" test_saturday_includes_friday_range_capped
run_test "Sunday includes full weekend" test_sunday_includes_full_weekend_range
run_test "Non-Friday stays single day range" test_non_friday_single_day_range
run_test "Future Friday does not reverse range" test_future_friday_does_not_reverse_range
run_test "Empty date defaults to previous working day" test_empty_date_default

# Deduplication tests
run_test "PR deduplication across sections" test_deduplication
run_test "Authored PRs are collected per repository" test_authored_prs_are_collected_per_repository
run_test "Commit subtask ticket appears from commit message" test_commit_subtask_ticket_visible
run_test "Branch commits filtered by author date" test_branch_commits_filtered_by_authored_date
run_test "Parallel branch fetch keeps all branches" test_parallel_branch_fetch_keeps_all_branches
run_test "Activity database limits the branch lookup" test_activity_db_limits_branch_lookup
run_test "Activity database without range events scans GitHub" test_activity_db_without_range_events_scans_github
run_test "--github-scan ignores the activity database" test_github_scan_flag_ignores_activity_db
run_test "Broken activity database scans GitHub" test_broken_activity_db_scans_github
run_test "Activity database without repository events scans GitHub" test_activity_db_without_repo_events_scans_github
run_test "Activity database decides per repository" test_activity_db_decides_per_repository
run_test "Activity database reads touched branches" test_activity_db_reads_touched_branches
run_test "Activity database reads created PRs" test_activity_db_reads_created_prs
run_test "Activity database reads merged PRs" test_activity_db_reads_merged_prs
run_test "GitHub user is cached" test_github_user_is_cached
run_test "GitHub timeout is retried without HTML dump" test_github_timeout_is_retried_without_html_dump
run_test "Clipboard links Linear ticket IDs" test_clipboard_linear_id_links
run_test "--linear-urls prints full Linear URLs" test_linear_urls_flag
run_test "Linear flag precedence" test_linear_flag_precedence
run_test "Linear ticket links include issue titles" test_linear_ticket_link_includes_title
run_test "Single-repository branch summary omits repository slug" test_single_repository_branch_summary_omits_repository_slug
run_test "Same branch names stay separate per repository" test_same_branch_name_kept_separate_per_repo
run_test "Seen branch deduplication is repository-aware" test_pr_seen_branch_does_not_hide_other_repo_branch
run_test "Merged PR fallback includes resolved subtasks" test_merged_pr_commit_fallback_includes_subtasks
run_test "Merged-by fallback includes foreign-authored PRs" test_merged_by_user_includes_foreign_authored_pr
run_test "Repository selection with --full and --repos" test_repository_selection

# Summary
echo
echo "================================="
echo -e "Tests run: ${TESTS_RUN}"
echo -e "Tests passed: ${GREEN}${TESTS_PASSED}${NC}"
echo -e "Tests failed: ${RED}${TESTS_FAILED}${NC}"

if [ "$TESTS_FAILED" -eq 0 ]; then
    echo -e "\n${GREEN}All tests passed!${NC}"
    exit 0
else
    echo -e "\n${RED}Some tests failed!${NC}"
    exit 1
fi
