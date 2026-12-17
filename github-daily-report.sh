#!/bin/bash

# GitHub Daily Activity Report Generator with Comments Support
# Generates a summary of PRs authored, reviewed, and commented on with Linear ticket links

set -e

# Source date utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/date-utils.sh"

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Parse optional Linear flags and date argument (default to previous working day)
RESOLVE_LINEAR=false
LINEAR_URLS=false
LINEAR_LINKS=true
USE_FULL_REPOS=false
FORCE_GITHUB_SCAN=false
CLI_REPOS=""
RAW_DATE=""
for argument in "$@"; do
    if [ "$argument" = "--resolve-linear" ]; then
        RESOLVE_LINEAR=true
    elif [ "$argument" = "--linear-urls" ]; then
        LINEAR_URLS=true
    elif [ "$argument" = "--no-linear-links" ]; then
        LINEAR_LINKS=false
    elif [ "$argument" = "--full" ]; then
        USE_FULL_REPOS=true
    elif [ "$argument" = "--github-scan" ]; then
        FORCE_GITHUB_SCAN=true
    elif [[ "$argument" == --repos=* ]]; then
        CLI_REPOS="${argument#--repos=}"
    elif [ -z "$RAW_DATE" ]; then
        RAW_DATE="$argument"
    fi
done

DATE=$(parse_date "$RAW_DATE")
if [ $? -ne 0 ]; then
    exit 1
fi

# Validate the parsed date
if ! validate_date "$DATE"; then
    echo -e "${RED}Error: Invalid date: $DATE${NC}" >&2
    exit 1
fi

# Determine report date range (Friday -> include weekend, capped to today)
REPORT_RANGE=$(get_report_date_range "$DATE") || exit 1
IFS=' ' read -r REPORT_START_DATE REPORT_END_DATE <<< "$REPORT_RANGE"

START_OF_RANGE="${REPORT_START_DATE}T00:00:00Z"
END_OF_RANGE="${REPORT_END_DATE}T23:59:59Z"

DATE_LABEL="$REPORT_START_DATE"
if [ "$REPORT_START_DATE" != "$REPORT_END_DATE" ]; then
    DATE_LABEL="${REPORT_START_DATE} to ${REPORT_END_DATE}"
fi

echo -e "${BLUE}GitHub Activity Report for ${DATE_LABEL}${NC}"
echo "================================================"

# Configuration: variables already set in the environment win over the .env file
REPORT_ENV_FILE="${REPORT_ENV_FILE:-${SCRIPT_DIR}/.env}"
if [ -f "$REPORT_ENV_FILE" ]; then
    while IFS='=' read -r env_key env_value || [ -n "$env_key" ]; do
        env_key="${env_key#export }"
        case "$env_key" in ''|\#*) continue ;; esac
        env_value="${env_value%\"}"
        env_value="${env_value#\"}"
        if [ -z "${!env_key+x}" ]; then
            export "$env_key=$env_value"
        fi
    done < "$REPORT_ENV_FILE"
fi

if [ -n "$CLI_REPOS" ]; then
    GITHUB_REPOS="$CLI_REPOS"
elif [ "$USE_FULL_REPOS" = true ]; then
    if [ -z "$GITHUB_REPOS_FULL" ]; then
        echo -e "${RED}Error: --full needs GITHUB_REPOS_FULL. Set it in .env (see .env.example).${NC}" >&2
        exit 1
    fi
    GITHUB_REPOS="$GITHUB_REPOS_FULL"
fi

if [ -z "$GITHUB_REPOS" ]; then
    echo -e "${RED}Error: No repositories configured. Set GITHUB_REPOS in .env (see .env.example) or pass --repos=\"owner/repo ...\".${NC}" >&2
    exit 1
fi

if { [ "$RESOLVE_LINEAR" = true ] || [ "$LINEAR_URLS" = true ] || [ "$LINEAR_LINKS" = true ]; } && [ -z "$LINEAR_WORKSPACE" ]; then
    echo -e "${RED}Error: Linear links need LINEAR_WORKSPACE. Set it in .env (see .env.example) or pass --no-linear-links.${NC}" >&2
    exit 1
fi
echo -e "${PURPLE}Repositories: ${GITHUB_REPOS}${NC}"

# Lookback period in days (default: 3)
LOOKBACK_DAYS="${LOOKBACK_DAYS:-3}"

# Build repository filter for gh search
REPO_FILTER=""
for repo in $GITHUB_REPOS; do
    if [ -z "$REPO_FILTER" ]; then
        REPO_FILTER="repo:${repo}"
    else
        REPO_FILTER="${REPO_FILTER} repo:${repo}"
    fi
done

# Function to extract Linear ticket ID from text
extract_linear_ticket() {
    local text="$1"
    echo "$text" | grep -oE 'CHE(V4)?-[0-9]+' | head -1 || true
}

# Append ticket to a comma-separated list if not already present
append_ticket_unique() {
    local existing="$1"
    local ticket="$2"

    if [ -z "$ticket" ] || [ "$ticket" = "null" ]; then
        echo "$existing"
        return
    fi

    case ",$existing," in
        *",$ticket,"*)
            echo "$existing"
            ;;
        *)
            if [ -z "$existing" ]; then
                echo "$ticket"
            else
                echo "${existing},${ticket}"
            fi
            ;;
    esac
}

# Merge two comma-separated ticket lists while preserving order
merge_ticket_lists() {
    local existing="$1"
    local incoming="$2"
    local merged="$existing"
    local ticket
    local old_ifs="$IFS"

    IFS=','
    for ticket in $incoming; do
        merged=$(append_ticket_unique "$merged" "$ticket")
    done
    IFS="$old_ifs"

    echo "$merged"
}

get_repo_slug() {
    local repo="$1"

    if [ -z "$repo" ] || [ "$repo" = "null" ]; then
        echo ""
        return
    fi

    echo "$repo" | cut -d'/' -f2
}

build_branch_context_key() {
    local repo="$1"
    local branch="$2"

    if [ -z "$repo" ] || [ "$repo" = "null" ] || [ -z "$branch" ] || [ "$branch" = "null" ]; then
        echo ""
        return
    fi

    echo "${repo}__CTX__${branch}"
}

# Build a unique ticket list from commit context (branch, PR title, commit title, full message)
build_commit_ticket_list() {
    local branch="$1"
    local pr_title="$2"
    local commit_title="$3"
    local message="$4"
    local tickets=""
    local ticket=""

    ticket=$(extract_linear_ticket "$branch")
    tickets=$(append_ticket_unique "$tickets" "$ticket")

    ticket=$(extract_linear_ticket "$pr_title")
    tickets=$(append_ticket_unique "$tickets" "$ticket")

    ticket=$(extract_linear_ticket "$commit_title")
    tickets=$(append_ticket_unique "$tickets" "$ticket")

    ticket=$(extract_linear_ticket "$message")
    tickets=$(append_ticket_unique "$tickets" "$ticket")

    echo "$tickets"
}

# Choose the best ticket candidate for a commit output line
resolve_commit_ticket() {
    local branch="$1"
    local pr_title="$2"
    local commit_title="$3"
    local message="$4"
    local ticket_id=""

    # Prefer task references in commit text, then PR title, then branch
    ticket_id=$(extract_linear_ticket "$commit_title")
    if [ -z "$ticket_id" ]; then
        ticket_id=$(extract_linear_ticket "$message")
    fi
    if [ -z "$ticket_id" ]; then
        ticket_id=$(extract_linear_ticket "$pr_title")
    fi
    if [ -z "$ticket_id" ]; then
        ticket_id=$(extract_linear_ticket "$branch")
    fi

    echo "$ticket_id"
}

# Function to get Linear task title
get_linear_task_title() {
    local ticket_id="$1"
    
    # Validate ticket ID format to prevent injection
    if ! [[ "$ticket_id" =~ ^CHE(V4)?-[0-9]+$ ]]; then
        return 1
    fi
    
    # Check if Linear API key is available
    if [ -z "$LINEAR_API_KEY" ]; then
        return 1
    fi
    
    # Fetch task details from Linear
    local response=$(curl -s -X POST \
        -H "Authorization: $LINEAR_API_KEY" \
        -H "Content-Type: application/json" \
        -d "{\"query\": \"query { issue(id: \\\"$ticket_id\\\") { title } }\"}" \
        https://api.linear.app/graphql 2>/dev/null)
    
    if [ $? -eq 0 ]; then
        echo "$response" | jq -r '.data.issue.title // empty' 2>/dev/null
    fi
}

format_linear_ticket() {
    local ticket_id="$1"
    local linear_url="https://linear.app/${LINEAR_WORKSPACE}/issue/${ticket_id}"
    local linear_title

    if [ "$RESOLVE_LINEAR" != true ]; then
        if [ "$LINEAR_URLS" = true ]; then
            echo "$linear_url"
        elif [ "$LINEAR_LINKS" = true ]; then
            echo "[${ticket_id}](${linear_url})"
        else
            echo "$ticket_id"
        fi
        return
    fi

    linear_title=$(get_linear_task_title "$ticket_id")
    if [ -n "$linear_title" ]; then
        echo "[${ticket_id}: ${linear_title}](${linear_url})"
    else
        echo "[${ticket_id}](${linear_url})"
    fi
}


# GitHub sometimes answers with a 5xx or a timeout page. Retry those, and print a short error instead of the page.
gh_with_retry() {
    local step="$1"
    shift
    local output_file error_file attempt error_message
    output_file=$(mktemp)
    error_file=$(mktemp)

    for attempt in 1 2 3; do
        if gh "$@" > "$output_file" 2> "$error_file"; then
            cat "$output_file"
            rm -f "$output_file" "$error_file"
            return 0
        fi
        if ! grep -Eqi 'HTTP 5[0-9][0-9]|timeout|timed out|respond to your request in time|Bad Gateway|Service Unavailable' "$error_file"; then
            error_message=$(head -n 1 "$error_file" | cut -c1-200)
            break
        fi
        error_message="GitHub did not respond. Try again later."
        if [ "$attempt" -lt 3 ]; then
            echo -e "${YELLOW}    ⚠️  GitHub did not respond while ${step}; retrying...${NC}" >&2
            sleep "$attempt"
        fi
    done

    echo -e "${RED}Error: GitHub request failed while ${step}: ${error_message}${NC}" >&2
    rm -f "$output_file" "$error_file"
    return 1
}

# Run a command in the background with its output in a file, 8 at a time.
# A failed command leaves a <file>.failed marker. Call `wait` before you read the files.
background_job_count=0
start_background_job() {
    local output_file="$1"
    shift
    ( "$@" > "$output_file" 2>/dev/null || touch "${output_file}.failed" ) &
    background_job_count=$((background_job_count + 1))
    # ponytail: waits for each batch of 8, a job pool would keep 8 running if speed matters more
    if [ $((background_job_count % 8)) -eq 0 ]; then
        wait
    fi
}

# The GitHub user rarely changes, so keep it in a cache file. Delete the file after you change the GitHub account.
GITHUB_USER_CACHE="${GITHUB_USER_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/gh-daily-report/github-user}"
CURRENT_USER=""
CURRENT_USER_NAME=""
if [ -f "$GITHUB_USER_CACHE" ]; then
    IFS=$'\t' read -r CURRENT_USER CURRENT_USER_NAME < "$GITHUB_USER_CACHE" || true
fi
if [ -z "$CURRENT_USER" ]; then
    github_user_line=$(gh_with_retry "loading your GitHub user" api user --jq '[.login, (.name // "")] | @tsv')
    IFS=$'\t' read -r CURRENT_USER CURRENT_USER_NAME <<< "$github_user_line"
    if mkdir -p "$(dirname "$GITHUB_USER_CACHE")" 2>/dev/null; then
        printf '%s\n' "$github_user_line" > "$GITHUB_USER_CACHE" 2>/dev/null || true
    fi
fi
echo -e "${PURPLE}Current user: ${CURRENT_USER}${NC}"

# Temporary directory for storing results
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

# Initialize deduplication tracking arrays
# These will store PR numbers and branches that have been seen
# Note: Using a different approach for compatibility with older bash versions
# Initialize with delimiters to prevent substring matching issues
SEEN_PR_NUMBERS="|"
SEEN_PR_URLS="|"
SEEN_BRANCHES="|"

# Helper functions for tracking seen items
is_pr_seen() {
    local pr_number="$1"
    [[ "$SEEN_PR_NUMBERS" == *"|$pr_number|"* ]]
}

mark_pr_seen() {
    local pr_number="$1"
    SEEN_PR_NUMBERS="${SEEN_PR_NUMBERS}|$pr_number|"
}

is_url_seen() {
    local url="$1"
    [[ "$SEEN_PR_URLS" == *"|$url|"* ]]
}

mark_url_seen() {
    local url="$1"
    SEEN_PR_URLS="${SEEN_PR_URLS}|$url|"
}

is_branch_seen() {
    local branch_context="$1"
    [[ "$SEEN_BRANCHES" == *"|$branch_context|"* ]]
}

mark_branch_seen() {
    local branch_context="$1"
    SEEN_BRANCHES="${SEEN_BRANCHES}|$branch_context|"
}

echo -e "\n${YELLOW}Fetching your GitHub activity...${NC}"

# The agent activity hook (agent-activity/) records the git and gh commands of the agents.
# For each repository with events in the report range, read the created PRs, the merged PRs
# and the branches for commit discovery from the database.
# Use GitHub search for the other repositories (no agent work there, another machine, hook not installed).
AGENT_ACTIVITY_DB="${AGENT_ACTIVITY_DB:-$HOME/.local/share/agent-activity/activity.db}"

query_activity_db() {
    sqlite3 -readonly -cmd ".timeout 5000" "$AGENT_ACTIVITY_DB" "$1" 2>/dev/null || true
}

# One row for each repository and branch of an event: the directory of its last
# step, plus the branches that the command touched.
ACTIVITY_BRANCH_ROWS="
    SELECT repo, branch, ts FROM events
    UNION ALL
    SELECT json_extract(touched.value, '\$.remote'), json_extract(touched.value, '\$.branch'), events.ts
    FROM events, json_each(events.raw, '\$.touched') AS touched"

count_activity_events() {
    query_activity_db "
        SELECT count(*) FROM (${ACTIVITY_BRANCH_ROWS})
        WHERE lower(repo) = lower('$1') AND ts BETWEEN '${START_OF_RANGE}' AND '${END_OF_RANGE}'"
}

github_scan_repos="$GITHUB_REPOS"
activity_repos=""
if [ "$FORCE_GITHUB_SCAN" = false ] && command -v sqlite3 >/dev/null 2>&1 && [ -f "$AGENT_ACTIVITY_DB" ]; then
    github_scan_repos=""
    for repo in $GITHUB_REPOS; do
        activity_event_count=$(count_activity_events "$repo")
        case "$activity_event_count" in
            '' | *[!0-9]*) activity_event_count=0 ;;
        esac
        if [ "$activity_event_count" -eq 0 ]; then
            github_scan_repos="${github_scan_repos} ${repo}"
        else
            activity_repos="${activity_repos} ${repo}"
        fi
    done
fi
if [ -n "$activity_repos" ]; then
    echo -e "${YELLOW}  Using the agent activity database for:${activity_repos}. Pass --github-scan to use only GitHub search.${NC}"
fi

# Print "repository<TAB>PR selector" for each `gh pr <action>` command of the agents in the report range,
# for the repositories with database events. The selector is a PR number, URL or branch, as `gh pr view` takes it.
# `gh pr create` prints the PR URL. When the agent cut that output, use the --head branch or the branch of the event.
list_activity_prs() {
    local action="$1"
    [ -n "$activity_repos" ] || return 0
    query_activity_db "
        SELECT raw FROM events
        WHERE ts BETWEEN '${START_OF_RANGE}' AND '${END_OF_RANGE}'
          AND json_extract(raw, '\$.input.command') LIKE '%gh pr ${action}%'" \
    | jq -r --arg action "$action" --arg repos "$activity_repos" '
        def unquote: gsub("^[\"\\x27]|[\"\\x27]$"; "");
        def flag($short; $long):
            [.input.command | scan("(?:^|\\s)(?:-" + $short + "|--" + $long + ")(?:=|\\s+)([^\\s;&|)]+)") | .[0] | unquote] | last;
        ($repos | ascii_downcase | split(" ") | map(select(. != ""))) as $allowed
        | [(.output.stdout // .output.text // "") | scan("https://github\\.com/([^/\\s]+/[^/\\s]+)/pull/([0-9]+)")] as $urls
        | (.input.command | [scan("gh\\s+pr\\s+" + $action + "\\s+([^-\\s;&|)][^\\s;&|)]*)") | .[0] | unquote] | first) as $positional
        | (flag("R"; "repo") // .repo.remote) as $repo
        | (if $action == "create" and ($urls | length) > 0 then $urls[] | [.[0], .[1]]
           elif $action == "create" then [$repo, (flag("H"; "head") // .repo.branch)]
           else [($positional // "" | capture("github\\.com/(?<r>[^/\\s]+/[^/\\s]+)/pull/").r // $repo), ($positional // .repo.branch)]
           end)
        | select(.[0] != null and .[1] != null and .[1] != "" and .[1] != "HEAD" and (.[1] | startswith("-") | not))
        | select((.[0] | ascii_downcase) as $r | $allowed | index($r))
        | @tsv' 2>/dev/null | sort -u
}

# 1. Fetch PRs created during the report range, regardless of current state.
# GitHub search treats multiple repo qualifiers as an intersection, so search
# each configured repository separately before combining the results.
echo -e "${YELLOW}  - Searching for PRs you created on ${DATE_LABEL}...${NC}"
CREATED_QUALIFIER="${DATE}"
if [ "$REPORT_START_DATE" != "$REPORT_END_DATE" ]; then
    CREATED_QUALIFIER="${REPORT_START_DATE}..${REPORT_END_DATE}"
fi
: > "$TEMP_DIR/authored.ndjson"
authored_job=0
for repo in $github_scan_repos; do
    authored_job=$((authored_job + 1))
    printf '%s\n' "$repo" > "$TEMP_DIR/authored-search-${authored_job}.repo"
    start_background_job "$TEMP_DIR/authored-search-${authored_job}.json" \
        gh search prs --repo "$repo" --author @me --created "$CREATED_QUALIFIER" \
        --json number,title,url,repository,author,createdAt \
        --limit 100
done
created_pr_view_job=0
while IFS=$'\t' read -r repo pr_selector; do
    [ -n "$pr_selector" ] || continue
    created_pr_view_job=$((created_pr_view_job + 1))
    printf '%s\n' "$repo" > "$TEMP_DIR/created-pr-${created_pr_view_job}.repo"
    start_background_job "$TEMP_DIR/created-pr-${created_pr_view_job}.json" \
        gh pr view "$pr_selector" -R "$repo" --json number,title,url,headRefName,author,createdAt
done <<< "$(list_activity_prs create)"
wait

for authored_search_file in "$TEMP_DIR"/authored-search-*.json; do
    [ -f "$authored_search_file" ] || continue
    if [ -f "${authored_search_file}.failed" ]; then
        echo -e "${YELLOW}    ⚠️  Unable to search PRs in $(cat "${authored_search_file%.json}.repo"); continuing.${NC}" >&2
        continue
    fi
    jq -c '.[]' "$authored_search_file" >> "$TEMP_DIR/authored.ndjson"
done
for created_pr_file in "$TEMP_DIR"/created-pr-*.json; do
    [ -f "$created_pr_file" ] && [ ! -f "${created_pr_file}.failed" ] || continue
    jq -c --arg repo "$(cat "${created_pr_file%.json}.repo")" --arg user "$CURRENT_USER" \
        --arg start "$START_OF_RANGE" --arg end "$END_OF_RANGE" '
        select((.author.login // "") == $user and .createdAt >= $start and .createdAt <= $end)
        | . + {repository: {nameWithOwner: (.url | capture("github\\.com/(?<r>[^/]+/[^/]+)/pull/").r // $repo)}}' \
        "$created_pr_file" >> "$TEMP_DIR/authored.ndjson" 2>/dev/null || true
done
jq -s 'unique_by(.url)' "$TEMP_DIR/authored.ndjson" > "$TEMP_DIR/authored.json"

# GitHub search does not return the branch of a PR, so load the missing branches in parallel.
: > "$TEMP_DIR/authored-heads.ndjson"
head_job=0
while IFS=$'\t' read -r repo pr_number; do
    [ -n "$pr_number" ] || continue
    head_job=$((head_job + 1))
    printf '%s\t%s\n' "$repo" "$pr_number" > "$TEMP_DIR/authored-head-${head_job}.key"
    start_background_job "$TEMP_DIR/authored-head-${head_job}.txt" \
        gh pr view "$pr_number" -R "$repo" --json headRefName -q '.headRefName'
done <<< "$(jq -r '.[] | select((.headRefName // "") == "") | [.repository.nameWithOwner, .number] | @tsv' "$TEMP_DIR/authored.json")"
wait
for head_key_file in "$TEMP_DIR"/authored-head-*.key; do
    [ -f "$head_key_file" ] || continue
    head_file="${head_key_file%.key}.txt"
    [ -f "$head_file" ] && [ ! -f "${head_file}.failed" ] || continue
    IFS=$'\t' read -r repo pr_number < "$head_key_file"
    jq -cn --arg repo "$repo" --argjson number "$pr_number" --arg head "$(head -n 1 "$head_file")" \
        '{repo: $repo, number: $number, head: $head}' >> "$TEMP_DIR/authored-heads.ndjson"
done
jq --slurpfile heads "$TEMP_DIR/authored-heads.ndjson" '
    map(. as $pr
        | ($heads | map(select(.repo == $pr.repository.nameWithOwner and .number == $pr.number)) | first) as $found
        | if $found != null and $found.head != "" then . + {headRefName: $found.head} else . end)' \
    "$TEMP_DIR/authored.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/authored.json"

# 2. Fetch PRs where you submitted a formal review on the specific date
echo -e "${YELLOW}  - Searching for PRs you reviewed...${NC}"

# Get PRs potentially reviewed in the last N days
LOOKBACK_DATE=$(date -d "${REPORT_START_DATE} -${LOOKBACK_DAYS} days" -I 2>/dev/null || date -v-${LOOKBACK_DAYS}d -I)

# Validate date generation
if [ -z "$LOOKBACK_DATE" ] || [ "$LOOKBACK_DATE" = "" ]; then
    echo -e "${RED}Error: Failed to generate lookback date. Please check your date command and input.${NC}" >&2
    exit 1
fi

gh_with_retry "searching reviewed PRs" search prs ${REPO_FILTER} reviewed-by:@me updated:">=${LOOKBACK_DATE}" \
    --json number,title,url,repository,author \
    --limit 200 \
    > "$TEMP_DIR/reviewed_all.json"

# Filter to only PRs where we actually submitted a review on the specific date
echo "[]" > "$TEMP_DIR/reviewed.json"

review_job=0
while IFS= read -r pr_json; do
    [ -n "$pr_json" ] || continue
    review_job=$((review_job + 1))
    printf '%s\n' "$pr_json" > "$TEMP_DIR/review-check-${review_job}.pr"
    pr_number=$(echo "$pr_json" | jq -r '.number')
    repo=$(echo "$pr_json" | jq -r '.repository.nameWithOwner')

    # Check if we reviewed this PR on the specific date
    start_background_job "$TEMP_DIR/review-check-${review_job}.json" gh api graphql -f query="
    {
      repository(owner: \"$(echo "$repo" | cut -d'/' -f1)\", name: \"$(echo "$repo" | cut -d'/' -f2)\") {
        pullRequest(number: ${pr_number}) {
          headRefName
          reviews(first: 100) {
            nodes {
              author {
                login
              }
              createdAt
              submittedAt
            }
          }
        }
      }
    }"
done <<< "$(jq -c '.[]' "$TEMP_DIR/reviewed_all.json")"
wait

review_index=0
while [ "$review_index" -lt "$review_job" ]; do
    review_index=$((review_index + 1))
    review_pr_file="$TEMP_DIR/review-check-${review_index}.pr"
    review_data_file="$TEMP_DIR/review-check-${review_index}.json"
    [ -f "$review_data_file" ] && [ ! -f "${review_data_file}.failed" ] || continue

    reviewed_pr=$(jq -c --slurpfile pr "$review_pr_file" --arg user "$CURRENT_USER" --arg start_ts "$START_OF_RANGE" --arg end_ts "$END_OF_RANGE" '
      .data.repository.pullRequest as $details |
      select(($details.reviews.nodes // []) | any(
        (.author.login // "") == $user and
        ((.submittedAt // .createdAt // "") as $ts | ($ts != "" and $ts >= $start_ts and $ts <= $end_ts))
      )) |
      $pr[0] + {headRefName: ($details.headRefName // "")}
    ' "$review_data_file" 2>/dev/null || true)

    if [ -n "$reviewed_pr" ]; then
        jq --argjson pr "$reviewed_pr" '. += [$pr]' "$TEMP_DIR/reviewed.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/reviewed.json"
    fi
done

# Filter out your own PRs from reviewed list
jq --arg user "$CURRENT_USER" '[.[] | select(.author.login != $user)]' "$TEMP_DIR/reviewed.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/reviewed.json"

# 3. Fetch PRs where you commented on the specific date
echo -e "${YELLOW}  - Searching for PRs you commented on...${NC}"

# First, get a list of recently active PRs where you might have commented
# We look back N days to ensure we don't miss any PRs
LOOKBACK_DATE=$(date -d "${REPORT_START_DATE} -${LOOKBACK_DAYS} days" -I 2>/dev/null || date -v-${LOOKBACK_DAYS}d -I)

# Build GraphQL repository filter
GRAPHQL_REPO_FILTER=""
for repo in $GITHUB_REPOS; do
    if [ -n "$GRAPHQL_REPO_FILTER" ]; then
        GRAPHQL_REPO_FILTER="${GRAPHQL_REPO_FILTER} "
    fi
    GRAPHQL_REPO_FILTER="${GRAPHQL_REPO_FILTER}repo:${repo}"
done

gh_with_retry "searching commented PRs" api graphql -f query="
{
  search(first: 100, type: ISSUE, query: \"commenter:${CURRENT_USER} updated:>=${LOOKBACK_DATE} is:pr ${GRAPHQL_REPO_FILTER}\") {
    nodes {
      ... on PullRequest {
        number
        title
        url
        repository {
          nameWithOwner
        }
        author {
          login
        }
        headRefName
      }
    }
  }
}" --jq '.data.search.nodes' > "$TEMP_DIR/potential_commented.json"

# Now fetch timeline items for each PR to check actual comment dates
echo "" > "$TEMP_DIR/commented_only.json"
echo "[]" > "$TEMP_DIR/commented_only.json"

# Process each PR to check if we actually commented on the specified date
comment_job=0
while IFS= read -r pr_json; do
    [ -n "$pr_json" ] || continue
    comment_job=$((comment_job + 1))
    printf '%s\n' "$pr_json" > "$TEMP_DIR/comment-check-${comment_job}.pr"
    pr_number=$(echo "$pr_json" | jq -r '.number')
    repo=$(echo "$pr_json" | jq -r '.repository.nameWithOwner')

    # Fetch timeline items (comments and reviews) for this PR
    start_background_job "$TEMP_DIR/comment-check-${comment_job}.json" gh api graphql -f query="
    {
      repository(owner: \"$(echo "$repo" | cut -d'/' -f1)\", name: \"$(echo "$repo" | cut -d'/' -f2)\") {
        pullRequest(number: ${pr_number}) {
          timelineItems(first: 100, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW]) {
            nodes {
              __typename
              ... on IssueComment {
                author {
                  login
                }
                createdAt
              }
              ... on PullRequestReview {
                author {
                  login
                }
                createdAt
                submittedAt
              }
            }
          }
        }
      }
    }"
done <<< "$(jq -c '.[]' "$TEMP_DIR/potential_commented.json")"
wait

comment_index=0
while [ "$comment_index" -lt "$comment_job" ]; do
    comment_index=$((comment_index + 1))
    comment_pr_file="$TEMP_DIR/comment-check-${comment_index}.pr"
    timeline_data_file="$TEMP_DIR/comment-check-${comment_index}.json"
    [ -f "$timeline_data_file" ] && [ ! -f "${timeline_data_file}.failed" ] || continue

    # Keep the PR if the current user commented on the specific date and did not review it
    commented_pr=$(jq -c --slurpfile pr "$comment_pr_file" --slurpfile reviewed "$TEMP_DIR/reviewed.json" \
        --arg user "$CURRENT_USER" --arg start_ts "$START_OF_RANGE" --arg end_ts "$END_OF_RANGE" '
      select((.data.repository.pullRequest.timelineItems.nodes // []) | any(
        (.author.login // "") == $user and
        ((.submittedAt // .createdAt // "") as $ts | ($ts != "" and $ts >= $start_ts and $ts <= $end_ts))
      )) |
      $pr[0] |
      select(. as $candidate | $reviewed[0] | any(.number == $candidate.number and .repository.nameWithOwner == $candidate.repository.nameWithOwner) | not)
    ' "$timeline_data_file" 2>/dev/null || true)

    if [ -n "$commented_pr" ]; then
        jq --argjson pr "$commented_pr" '. += [$pr]' "$TEMP_DIR/commented_only.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/commented_only.json"
    fi
done

# Filter out authored PRs
jq --arg user "$CURRENT_USER" '[.[] | select(.author.login != $user)]' "$TEMP_DIR/commented_only.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/commented_only.json"

# Merge reviewed and commented PRs, removing duplicates
jq -s '
  (.[0] + .[1]) | 
  unique_by(.number) |
  sort_by(.number)
' "$TEMP_DIR/reviewed.json" "$TEMP_DIR/commented_only.json" > "$TEMP_DIR/all_reviews.json"

# 4. Fetch commits made on the specific date
echo -e "${YELLOW}  - Searching for commits you made on ${DATE_LABEL}...${NC}"
echo "[]" > "$TEMP_DIR/commits.json"

# GraphQL helper queries for commit discovery
IFS='' read -r -d '' BRANCHES_QUERY <<'EOF' || true
query($owner: String!, $name: String!, $cursor: String) {
  repository(owner: $owner, name: $name) {
    refs(refPrefix: "refs/heads/", first: 100, after: $cursor, orderBy: {field: ALPHABETICAL, direction: ASC}) {
      pageInfo {
        hasNextPage
        endCursor
      }
      nodes {
        name
        target {
          __typename
          ... on Commit {
            committedDate
          }
        }
      }
    }
  }
}
EOF

# history since/until filter on the commit date, which a rebase moves to the rebase day.
# Query everything committed since the range start and filter on authoredDate in jq instead.
# ponytail: first 100 only, so very old report dates on busy branches can miss commits; paginate if that matters.
IFS='' read -r -d '' COMMITS_BY_BRANCH_QUERY <<'EOF' || true
query($owner: String!, $name: String!, $branch: String!, $since: GitTimestamp!) {
  repository(owner: $owner, name: $name) {
    ref(qualifiedName: $branch) {
      name
      target {
        ... on Commit {
          history(first: 100, since: $since) {
            nodes {
              oid
              message
              authoredDate
              author {
                name
                email
                user {
                  login
                }
              }
              associatedPullRequests(first: 1) {
                nodes {
                  number
                  title
                  url
                  headRefName
                  createdAt
                }
              }
            }
          }
        }
      }
    }
  }
}
EOF

# Search for commits in each repository: find the branches, fetch their commits in parallel, then filter them in order
: > "$TEMP_DIR/branch_fetches.tsv"
branch_fetch_count=0

queue_branch_commit_fetch() {
    local repo="$1"
    local branch_name="$2"
    local branch_payload_file

    branch_fetch_count=$((branch_fetch_count + 1))
    branch_payload_file="$TEMP_DIR/branch_commits_${branch_fetch_count}.json"
    printf '%s\t%s\t%s\n' "$branch_payload_file" "$repo" "$branch_name" >> "$TEMP_DIR/branch_fetches.tsv"
    start_background_job "$branch_payload_file" gh api graphql \
        -f query="$COMMITS_BY_BRANCH_QUERY" \
        -F owner="$(echo "$repo" | cut -d'/' -f1)" \
        -F name="$(echo "$repo" | cut -d'/' -f2)" \
        -F branch="refs/heads/${branch_name}" \
        -F since="$START_OF_RANGE"
}

# Widen the window by one day on each side, because the report range is in UTC and the work is in local time.
list_activity_branches() {
    query_activity_db "
        SELECT DISTINCT branch FROM (${ACTIVITY_BRANCH_ROWS})
        WHERE lower(repo) = lower('$1') AND branch IS NOT NULL AND branch != 'HEAD'
          AND ts BETWEEN strftime('%Y-%m-%dT%H:%M:%SZ', '${START_OF_RANGE}', '-1 day')
                     AND strftime('%Y-%m-%dT%H:%M:%SZ', '${END_OF_RANGE}', '+1 day')
        ORDER BY branch"
}

for repo in $activity_repos; do
    while IFS= read -r branch_name; do
        [ -n "$branch_name" ] && queue_branch_commit_fetch "$repo" "$branch_name"
    done <<< "$(list_activity_branches "$repo")"
done

for repo in $github_scan_repos; do
    owner="$(echo "$repo" | cut -d'/' -f1)"
    name="$(echo "$repo" | cut -d'/' -f2)"
    cursor=""

    while :; do
        if [ -n "$cursor" ]; then
            if ! branches_payload=$(gh api graphql \
                -f query="$BRANCHES_QUERY" \
                -F owner="$owner" \
                -F name="$name" \
                -F cursor="$cursor" 2>/dev/null); then
                echo -e "${YELLOW}    ⚠️  Unable to list branches for ${repo}; skipping commit lookup.${NC}" >&2
                break
            fi
        else
            if ! branches_payload=$(gh api graphql \
                -f query="$BRANCHES_QUERY" \
                -F owner="$owner" \
                -F name="$name" 2>/dev/null); then
                echo -e "${YELLOW}    ⚠️  Unable to list branches for ${repo}; skipping commit lookup.${NC}" >&2
                break
            fi
        fi

        if [ -z "$branches_payload" ]; then
            echo -e "${YELLOW}    ⚠️  Unable to list branches for ${repo}; skipping commit lookup.${NC}" >&2
            break
        fi

        if echo "$branches_payload" | jq -e '.errors' >/dev/null 2>&1; then
            echo -e "${YELLOW}    ⚠️  GraphQL error while listing branches for ${repo}; skipping.${NC}" >&2
            break
        fi

        # Extract branch names from the payload
        branch_names=$(echo "$branches_payload" | jq -r '
          .data.repository.refs.nodes[]? |
          [.name, (if .target.__typename == "Commit" then (.target.committedDate // "") else "" end)] | @tsv
        ' 2>/dev/null || true)

        if [ -n "$branch_names" ]; then
            while IFS=$'\t' read -r branch_name tip_date; do
                [ -z "$branch_name" ] && continue

                # Skip branches whose tip commit predates the requested day to avoid expensive lookups
                if [ -n "$tip_date" ] && [[ "$tip_date" < "$START_OF_RANGE" ]]; then
                    continue
                fi

                queue_branch_commit_fetch "$repo" "$branch_name"
            done <<< "$branch_names"
        fi

        has_next=$(echo "$branches_payload" | jq -r '.data.repository.refs.pageInfo.hasNextPage // false')
        cursor=$(echo "$branches_payload" | jq -r '.data.repository.refs.pageInfo.endCursor // ""')

        if [ "$has_next" != "true" ] || [ -z "$cursor" ] || [ "$cursor" = "null" ]; then
            break
        fi
    done
done
wait

while IFS=$'\t' read -r branch_payload_file repo branch_name; do
    if [ -f "${branch_payload_file}.failed" ]; then
        echo -e "${YELLOW}      ⚠️  Failed to load commits for ${repo}:${branch_name}.${NC}" >&2
        continue
    fi

    commit_payload=$(cat "$branch_payload_file")
    if [ -z "$commit_payload" ]; then
        continue
    fi

    if echo "$commit_payload" | jq -e '.errors' >/dev/null 2>&1; then
        echo -e "${YELLOW}      ⚠️  GraphQL error on ${repo}:${branch_name}; skipping branch.${NC}" >&2
        continue
    fi

    filtered_commits=$(echo "$commit_payload" | jq \
      --arg user_login "$CURRENT_USER" \
      --arg user_name "$CURRENT_USER_NAME" \
      --arg repo "$repo" \
      --arg branch "$branch_name" \
      --arg start "$START_OF_RANGE" \
      --arg end "$END_OF_RANGE" '
      [.data.repository.ref.target.history.nodes[]? // empty |
       select(.authoredDate >= $start and .authoredDate <= $end) |
       select(
         (.author.user.login // "") == $user_login or
         (.author.name // "") == $user_login or
         ($user_name != "" and (.author.name // "") == $user_name)
       ) |
       . + {repository: $repo, branchName: $branch, source: "daily_commit"}]' 2>/dev/null || echo "[]")

    if [ -n "$filtered_commits" ] && [ "$filtered_commits" != "[]" ]; then
        jq --argjson new_commits "$filtered_commits" '
          . as $existing |
          ($existing + $new_commits) |
          unique_by(.oid)
        ' "$TEMP_DIR/commits.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/commits.json"
    fi
done < "$TEMP_DIR/branch_fetches.tsv"

# 5. Fetch commits from PRs you merged during the report range.
# This preserves resolution/subtask context when source branches are deleted or commits were authored earlier.
echo -e "${YELLOW}  - Searching for merged PRs you closed on ${DATE_LABEL}...${NC}"
echo "[]" > "$TEMP_DIR/merged_authored.json"

MERGED_QUALIFIER="${REPORT_START_DATE}"
if [ "$REPORT_START_DATE" != "$REPORT_END_DATE" ]; then
    MERGED_QUALIFIER="${REPORT_START_DATE}..${REPORT_END_DATE}"
fi

MERGED_SEARCH_REPO_FILTER=""
for repo in $github_scan_repos; do
    MERGED_SEARCH_REPO_FILTER="${MERGED_SEARCH_REPO_FILTER} repo:${repo}"
done

if [ -z "$MERGED_SEARCH_REPO_FILTER" ]; then
    :
elif ! merged_search_payload=$(gh api graphql -f query="
{
  search(first: 100, type: ISSUE, query: \"is:pr is:merged merged:${MERGED_QUALIFIER}${MERGED_SEARCH_REPO_FILTER}\") {
    nodes {
      ... on PullRequest {
        number
        title
        url
        headRefName
        repository {
          nameWithOwner
        }
        author {
          login
        }
        mergedBy {
          login
        }
      }
    }
  }
}" 2>/dev/null); then
    echo -e "${YELLOW}    ⚠️  Unable to search merged PRs for ${DATE_LABEL}; continuing without merge fallback.${NC}" >&2
    echo "[]" > "$TEMP_DIR/merged_authored.json"
else
    echo "$merged_search_payload" | jq --arg user "$CURRENT_USER" '
      [.data.search.nodes[]? |
       select((.mergedBy.login // "") == $user) |
       {
         number,
         title,
         url,
         headRefName,
         repository,
         author
       }]
    ' > "$TEMP_DIR/merged_authored.json"
fi

# Load the commits of each merged PR in parallel. A PR from the activity database
# is kept only when you merged it in the report range, because the agent command can have failed.
merged_job=0
queue_merged_pr_view() {
    merged_job=$((merged_job + 1))
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" > "$TEMP_DIR/merged-pr-${merged_job}.key"
    start_background_job "$TEMP_DIR/merged-pr-${merged_job}.json" \
        gh pr view "$2" -R "$1" --json number,title,url,headRefName,commits,mergedAt,mergedBy
}
while IFS=$'\t' read -r repo pr_number; do
    [ -n "$pr_number" ] && [ "$pr_number" != "null" ] && [ -n "$repo" ] && [ "$repo" != "null" ] || continue
    queue_merged_pr_view "$repo" "$pr_number" false
done <<< "$(jq -r '.[] | [.repository.nameWithOwner, .number] | @tsv' "$TEMP_DIR/merged_authored.json")"
while IFS=$'\t' read -r repo pr_selector; do
    [ -n "$pr_selector" ] || continue
    queue_merged_pr_view "$repo" "$pr_selector" true
done <<< "$(list_activity_prs merge)"
wait

for merged_key_file in "$TEMP_DIR"/merged-pr-*.key; do
    [ -f "$merged_key_file" ] || continue
    IFS=$'\t' read -r repo pr_number should_check_merge < "$merged_key_file"
    merged_pr_file="${merged_key_file%.key}.json"

    if [ ! -f "$merged_pr_file" ] || [ -f "${merged_pr_file}.failed" ]; then
        echo -e "${YELLOW}    ⚠️  Failed to load merged PR commits for ${repo}#${pr_number}.${NC}" >&2
        continue
    fi
    pr_payload=$(cat "$merged_pr_file")

    if [ "$should_check_merge" = true ] && ! echo "$pr_payload" | jq -e --arg user "$CURRENT_USER" \
        --arg start "$START_OF_RANGE" --arg end "$END_OF_RANGE" '
        (.mergedBy.login // "") == $user and (.mergedAt // "") >= $start and (.mergedAt // "") <= $end' >/dev/null 2>&1; then
        continue
    fi

    merged_pr_commits=$(echo "$pr_payload" | jq \
        --arg user_login "$CURRENT_USER" \
        --arg user_name "$CURRENT_USER_NAME" \
        --arg repo "$repo" '
      . as $pr |
      [($pr.commits // [])[]? |
       select(
         ([.authors[]?.login // empty] | index($user_login)) != null or
         ([.authors[]?.name // empty] | index($user_login)) != null or
         ($user_name != "" and ([.authors[]?.name // empty] | index($user_name)) != null)
       ) |
       {
         oid: .oid,
         message: ((.messageHeadline // "") + (if (.messageBody // "") != "" then "\n\n" + (.messageBody // "") else "" end)),
         authoredDate: .authoredDate,
         author: {
           name: (.authors[0].name // ""),
           email: (.authors[0].email // ""),
           user: {
             login: (.authors[0].login // "")
           }
         },
         associatedPullRequests: {
           nodes: [
             {
               number: ($pr.number // 0),
               title: ($pr.title // ""),
               url: ($pr.url // ""),
               headRefName: ($pr.headRefName // "")
             }
           ]
         },
         repository: $repo,
         branchName: ($pr.headRefName // ("pr-" + (($pr.number // 0) | tostring))),
         source: "merged_pr_commit"
       }
      ]' 2>/dev/null || echo "[]")

    if [ -n "$merged_pr_commits" ] && [ "$merged_pr_commits" != "[]" ]; then
        jq --argjson new_commits "$merged_pr_commits" '
          . as $existing |
          ($existing + $new_commits) |
          unique_by(.oid)
        ' "$TEMP_DIR/commits.json" > "$TEMP_DIR/temp.json" && mv "$TEMP_DIR/temp.json" "$TEMP_DIR/commits.json"
    fi
done

# Preserve full commit list for summary statistics before filtering
cp "$TEMP_DIR/commits.json" "$TEMP_DIR/commits_all.json"

# Keep repository context only when the report covers more than one codebase.
ACTIVE_REPO_COUNT=$(jq -s '[.[][]? | (.repository.nameWithOwner? // .repository? // empty)] | unique | length' \
    "$TEMP_DIR/authored.json" "$TEMP_DIR/all_reviews.json" "$TEMP_DIR/commits_all.json")

# Function to process a PR and format the output
process_pr() {
    local pr_json="$1"
    local pr_type="$2"
    local format="${3:-markdown}"  # default to markdown
    
    local number=$(echo "$pr_json" | jq -r '.number')
    local title=$(echo "$pr_json" | jq -r '.title')
    local url=$(echo "$pr_json" | jq -r '.url')
    local repo=$(echo "$pr_json" | jq -r '.repository.nameWithOwner')
    local author=$(echo "$pr_json" | jq -r '.author.login // ""')
    local branch=$(echo "$pr_json" | jq -r '.headRefName // ""')
    
    # If we don't have branch from the initial data, fetch it
    if [ -z "$branch" ] || [ "$branch" = "null" ]; then
        branch=$(gh pr view "$number" -R "$repo" --json headRefName -q '.headRefName' 2>/dev/null || echo "")
    fi
    
    local ticket_id=$(extract_linear_ticket "$branch")
    if [ -z "$ticket_id" ]; then
        ticket_id=$(extract_linear_ticket "$title")
    fi
    
    if [ -n "$ticket_id" ]; then
        local linear_ticket=$(format_linear_ticket "$ticket_id")

        if [ "$format" = "slack" ]; then
            echo "${linear_ticket} - ${title} - PR #${number} (${url})"
        else
            echo "${linear_ticket} - ${title} [PR #${number}](${url})"
        fi
    else
        # No Linear ticket
        if [ "$pr_type" = "code-review" ] && [ -n "$author" ]; then
            if [ "$format" = "slack" ]; then
                echo "PR #${number}: ${title} (${url}) by @${author}"
            else
                echo "[PR #${number}: ${title}](${url}) by @${author}"
            fi
        else
            if [ "$format" = "slack" ]; then
                echo "PR #${number}: ${title} (${url})"
            else
                echo "[PR #${number}: ${title}](${url})"
            fi
        fi
    fi
}

# Function to process a commit and format the output
process_commit() {
    local commit_json="$1"
    local format="${2:-markdown}"  # default to markdown
    
    local message=$(echo "$commit_json" | jq -r '.message')
    local oid=$(echo "$commit_json" | jq -r '.oid' | cut -c1-7)
    local repo=$(echo "$commit_json" | jq -r '.repository')
    local repo_slug=$(get_repo_slug "$repo")
    local pr_data=$(echo "$commit_json" | jq -r '.associatedPullRequests.nodes[0] // empty')
    local branch=$(echo "$commit_json" | jq -r '.branchName // ""')
    
    # Extract first line of commit message
    local commit_title=$(echo "$message" | head -1)
    
    if [ -n "$pr_data" ] && [ "$pr_data" != "null" ]; then
        local pr_number=$(echo "$pr_data" | jq -r '.number')
        local pr_title=$(echo "$pr_data" | jq -r '.title // ""')
        local pr_url=$(echo "$pr_data" | jq -r '.url')
        local pr_branch=$(echo "$pr_data" | jq -r '.headRefName // ""')
        if [ -n "$pr_branch" ] && [ "$pr_branch" != "null" ]; then
            branch="$pr_branch"
        fi
        local ticket_id=$(resolve_commit_ticket "$branch" "$pr_title" "$commit_title" "$message")
        
        if [ -n "$ticket_id" ]; then
            local linear_ticket=$(format_linear_ticket "$ticket_id")

            if [ "$format" = "slack" ]; then
                echo "${linear_ticket} - ${commit_title} - PR #${pr_number} (${pr_url})"
            else
                echo "${linear_ticket} - ${commit_title} [PR #${pr_number}](${pr_url})"
            fi
        else
            if [ "$format" = "slack" ]; then
                echo "${commit_title} - PR #${pr_number} (${pr_url})"
            else
                echo "${commit_title} [PR #${pr_number}](${pr_url})"
            fi
        fi
    else
        # Commit without PR
        local ticket_id=$(resolve_commit_ticket "$branch" "" "$commit_title" "$message")
        if [ -n "$ticket_id" ]; then
            local linear_ticket=$(format_linear_ticket "$ticket_id")

            if [ "$format" = "slack" ]; then
                echo "${linear_ticket} - ${commit_title} (${oid})"
            else
                echo "${linear_ticket} - ${commit_title} (${oid})"
            fi
        else
            if [ "$ACTIVE_REPO_COUNT" -gt 1 ] && [ -n "$repo_slug" ]; then
                echo "${commit_title} in \`${repo_slug}\` (${oid})"
            else
                echo "${commit_title} (${oid})"
            fi
        fi
    fi
}

# Generate report
echo -e "\n${GREEN}## Daily GitHub Activity Summary${NC}"
echo -e "${GREEN}Date: ${DATE_LABEL}${NC}\n"

# Build the report content once
REPORT_CONTENT=""

# Process authored PRs
authored_count=$(jq 'length' "$TEMP_DIR/authored.json")
if [ "$authored_count" -gt 0 ]; then
    REPORT_CONTENT+="Pull Requests Created:\n"
    
    # Process authored PRs without subshell to preserve variable changes
    authored_lines=$(jq -c '.[]' "$TEMP_DIR/authored.json")
    while IFS= read -r pr_json; do
        [ -z "$pr_json" ] && continue
        
        # Track PR for deduplication
        pr_number=$(echo "$pr_json" | jq -r '.number')
        pr_url=$(echo "$pr_json" | jq -r '.url')
        repo=$(echo "$pr_json" | jq -r '.repository.nameWithOwner // ""')
        branch=$(echo "$pr_json" | jq -r '.headRefName // ""')
        branch_context=$(build_branch_context_key "$repo" "$branch")

        mark_pr_seen "$pr_number"
        mark_url_seen "$pr_url"
        if [ -n "$branch_context" ]; then
            mark_branch_seen "$branch_context"
        fi
        
        output=$(process_pr "$pr_json" "impl")
        REPORT_CONTENT+="• $output\n"
    done <<< "$authored_lines"
    REPORT_CONTENT+="\n"
fi

# Process reviewed/commented PRs
review_count=$(jq 'length' "$TEMP_DIR/all_reviews.json")
if [ "$review_count" -gt 0 ]; then
    # Track if we actually display any reviews after deduplication
    review_displayed=0
    REVIEW_SECTION=""
    
    # Process reviews without subshell to preserve variable changes
    review_lines=$(jq -c '.[]' "$TEMP_DIR/all_reviews.json")
    while IFS= read -r pr_json; do
        [ -z "$pr_json" ] && continue
        
        # Check if this PR was already shown in authored section
        pr_number=$(echo "$pr_json" | jq -r '.number')
        pr_url=$(echo "$pr_json" | jq -r '.url')
        repo=$(echo "$pr_json" | jq -r '.repository.nameWithOwner // ""')
        branch=$(echo "$pr_json" | jq -r '.headRefName // ""')
        branch_context=$(build_branch_context_key "$repo" "$branch")
        
        # Skip if already shown
        if is_pr_seen "$pr_number" || is_url_seen "$pr_url"; then
            continue
        fi
        
        # Track for next section
        mark_pr_seen "$pr_number"
        mark_url_seen "$pr_url"
        if [ -n "$branch_context" ]; then
            mark_branch_seen "$branch_context"
        fi
        
        output=$(process_pr "$pr_json" "code-review")
        REVIEW_SECTION+="• $output\n"
        review_displayed=$((review_displayed + 1))
    done <<< "$review_lines"
    
    # Only add section if we have reviews to display
    if [ "$review_displayed" -gt 0 ]; then
        REPORT_CONTENT+="Code Reviews & Comments:\n"
        REPORT_CONTENT+="$REVIEW_SECTION"
        REPORT_CONTENT+="\n"
    fi
fi

# Process commits
commit_total_count=$(jq '[.[] | select((.source // "daily_commit") == "daily_commit")] | length' "$TEMP_DIR/commits_all.json")
merged_resolution_count=$(jq '
  [.[] |
   select((.source // "") == "merged_pr_commit") |
   (.associatedPullRequests.nodes[0].number // empty)] |
  unique |
  length
' "$TEMP_DIR/commits_all.json")
commit_display_count=$(jq 'length' "$TEMP_DIR/commits.json")
if [ "$commit_display_count" -gt 0 ]; then
    # Track if we actually display any commits after deduplication
    displayed_branches=0
    COMMITS_SECTION=""
    
    # First, group commits by branch
    # Using bash 3.x compatible approach (no associative arrays)
    # Format: branch_name|total_count|daily_count|merged_count|linear_tickets_csv|pr_number|pr_url
    BRANCH_GROUPS=""
    
    # Process commits to group by branch
    commit_lines=$(jq -c '.[]' "$TEMP_DIR/commits.json")
    while IFS= read -r commit_json; do
        [ -z "$commit_json" ] && continue
        
        # Reset PR variables for each commit
        pr_number=""
        pr_url=""
        
        # Extract branch from commit data first, then check PR info
        message=$(echo "$commit_json" | jq -r '.message // ""')
        commit_title=$(echo "$message" | head -1)
        branch=$(echo "$commit_json" | jq -r '.branchName // ""')
        repo=$(echo "$commit_json" | jq -r '.repository // ""')
        pr_data=$(echo "$commit_json" | jq -r '.associatedPullRequests.nodes[0] // empty')
        pr_title=""
        branch_ticket=""
        pr_title_ticket=""
        commit_title_ticket=""
        message_ticket=""
        extra_commit_ticket=""
        is_seen_context=0
        commit_source=$(echo "$commit_json" | jq -r '.source // "daily_commit"')
        daily_increment=1
        merged_increment=0
        if [ "$commit_source" = "merged_pr_commit" ]; then
            daily_increment=0
            merged_increment=1
        fi

        if [ -n "$pr_data" ] && [ "$pr_data" != "null" ]; then
            pr_number=$(echo "$pr_data" | jq -r '.number')
            pr_url=$(echo "$pr_data" | jq -r '.url')
            pr_title=$(echo "$pr_data" | jq -r '.title // ""')
            # Use PR branch if available, otherwise use commit branch
            pr_branch=$(echo "$pr_data" | jq -r '.headRefName // ""')
            if [ -n "$pr_branch" ] && [ "$pr_branch" != "null" ]; then
                branch="$pr_branch"
            fi
        fi

        branch_context=$(build_branch_context_key "$repo" "$branch")

        branch_ticket=$(extract_linear_ticket "$branch")
        pr_title_ticket=$(extract_linear_ticket "$pr_title")
        commit_title_ticket=$(extract_linear_ticket "$commit_title")
        message_ticket=$(extract_linear_ticket "$message")

        if [ -n "$commit_title_ticket" ] && [ "$commit_title_ticket" != "$branch_ticket" ] && [ "$commit_title_ticket" != "$pr_title_ticket" ]; then
            extra_commit_ticket="$commit_title_ticket"
        elif [ -n "$message_ticket" ] && [ "$message_ticket" != "$branch_ticket" ] && [ "$message_ticket" != "$pr_title_ticket" ]; then
            extra_commit_ticket="$message_ticket"
        fi

        if [ -n "$pr_number" ] && [ -n "$pr_url" ]; then
            if is_pr_seen "$pr_number" || is_url_seen "$pr_url"; then
                is_seen_context=1
            fi
        fi

        if [ -n "$branch_context" ] && is_branch_seen "$branch_context"; then
            is_seen_context=1
        fi

        # Skip deduplicated commits unless they introduce an additional ticket
        if [ "$is_seen_context" -eq 1 ] && [ -z "$extra_commit_ticket" ]; then
            continue
        fi

        # If we have a branch (from commit or PR), track it
        if [ -n "$branch" ] && [ "$branch" != "null" ]; then
            ticket_list=$(build_commit_ticket_list "$branch" "$pr_title" "$commit_title" "$message")
            
            # Check if this branch is already in our groups
            found_branch=0
            NEW_GROUPS=""
            while IFS='#' read -r group_entry; do
                [ -z "$group_entry" ] && continue
                branch_context_name=$(echo "$group_entry" | cut -d'|' -f1)
                repo_name=$(echo "$group_entry" | cut -d'|' -f2)
                branch_name=$(echo "$group_entry" | cut -d'|' -f3)
                count=$(echo "$group_entry" | cut -d'|' -f4)
                daily_count=$(echo "$group_entry" | cut -d'|' -f5)
                merged_count=$(echo "$group_entry" | cut -d'|' -f6)
                existing_tickets=$(echo "$group_entry" | cut -d'|' -f7)
                existing_pr=$(echo "$group_entry" | cut -d'|' -f8)
                existing_url=$(echo "$group_entry" | cut -d'|' -f9)
                
                if [ "$branch_context_name" = "$branch_context" ]; then
                    count=$((count + 1))
                    daily_count=$((daily_count + daily_increment))
                    merged_count=$((merged_count + merged_increment))
                    found_branch=1
                    # Keep first PR info if we don't have one
                    if [ -z "$existing_pr" ] || [ "$existing_pr" = "null" ] || [ "$existing_pr" = "" ]; then
                        existing_pr="$pr_number"
                        existing_url="$pr_url"
                    fi
                    # Merge tickets discovered from branch/PR/commit context
                    existing_tickets=$(merge_ticket_lists "$existing_tickets" "$ticket_list")
                fi
                NEW_GROUPS+="${branch_context_name}|${repo_name}|${branch_name}|${count}|${daily_count}|${merged_count}|${existing_tickets}|${existing_pr}|${existing_url}#"
            done <<< "${BRANCH_GROUPS//\#/$'\n'}"
            
            if [ "$found_branch" -eq 0 ]; then
                # Add new branch
                NEW_GROUPS+="${branch_context}|${repo}|${branch}|1|${daily_increment}|${merged_increment}|${ticket_list}|${pr_number}|${pr_url}#"
            fi
            BRANCH_GROUPS="$NEW_GROUPS"
        else
            # Commit without branch - process individually
            output=$(process_commit "$commit_json")
            COMMITS_SECTION+="• $output\n"
            displayed_branches=$((displayed_branches + 1))
        fi
    done <<< "$commit_lines"
    
    # Now process grouped branches
    while IFS='#' read -r group_entry; do
        [ -z "$group_entry" ] && continue
        
        branch_context=$(echo "$group_entry" | cut -d'|' -f1)
        repo=$(echo "$group_entry" | cut -d'|' -f2)
        branch=$(echo "$group_entry" | cut -d'|' -f3)
        count=$(echo "$group_entry" | cut -d'|' -f4)
        daily_count=$(echo "$group_entry" | cut -d'|' -f5)
        merged_count=$(echo "$group_entry" | cut -d'|' -f6)
        ticket_list=$(echo "$group_entry" | cut -d'|' -f7)
        ticket_id=$(echo "$ticket_list" | cut -d',' -f1)
        additional_tickets=$(echo "$ticket_list" | cut -d',' -f2-)
        pr_number=$(echo "$group_entry" | cut -d'|' -f8)
        pr_url=$(echo "$group_entry" | cut -d'|' -f9)
        repo_slug=$(get_repo_slug "$repo")
        repo_context=""
        if [ "$ACTIVE_REPO_COUNT" -gt 1 ] && [ -n "$repo_slug" ]; then
            repo_context=" in \`${repo_slug}\`"
        fi
        
        # Mark branch as seen
        if [ -n "$branch_context" ]; then
            mark_branch_seen "$branch_context"
        fi
        if [ -n "$pr_number" ] && [ "$pr_number" != "null" ]; then
            mark_pr_seen "$pr_number"
            mark_url_seen "$pr_url"
        fi
        
        # Format the branch summary
        if [ -n "$ticket_id" ] && [ "$ticket_id" != "null" ]; then
            linear_ticket=$(format_linear_ticket "$ticket_id")
            base_msg="${linear_ticket} - development${repo_context} on \`${branch}\`"
        else
            base_msg="Development${repo_context} on \`${branch}\`"
        fi
        
        if [ "$daily_count" -gt 1 ] && [ "$merged_count" -gt 0 ]; then
            base_msg+=" (${daily_count} commits + ${merged_count} merged-PR commits)"
        elif [ "$daily_count" -gt 1 ]; then
            base_msg+=" (${daily_count} commits)"
        elif [ "$daily_count" -eq 1 ] && [ "$merged_count" -gt 0 ]; then
            base_msg+=" (1 commit + ${merged_count} merged-PR commits)"
        elif [ "$daily_count" -eq 0 ] && [ "$merged_count" -gt 0 ]; then
            base_msg+=" (merged PR with ${merged_count} historical commits)"
        fi

        # Add PR reference if available
        if [ -n "$pr_number" ] && [ "$pr_number" != "null" ] && [ "$pr_number" != "" ]; then
            base_msg+=" [PR #${pr_number}](${pr_url})"
        fi

        # Add additional tickets when commit messages reference subtasks
        if [ -n "$additional_tickets" ] && [ "$additional_tickets" != "$ticket_list" ]; then
            related_links=""
            old_ifs="$IFS"
            IFS=','
            for related_ticket in $additional_tickets; do
                [ -z "$related_ticket" ] && continue
                related_links+="\n    ◦ $(format_linear_ticket "$related_ticket")"
            done
            IFS="$old_ifs"

            if [ -n "$related_links" ]; then
                base_msg+="\n  related:${related_links}"
            fi
        fi
        
        COMMITS_SECTION+="• ${base_msg}\n"
        displayed_branches=$((displayed_branches + 1))
    done <<< "${BRANCH_GROUPS//\#/$'\n'}"
    
    # Only add section if we have commits to display
    if [ "$displayed_branches" -gt 0 ]; then
        REPORT_CONTENT+="Commits, Merges, Resolutions:\n"
        REPORT_CONTENT+="$COMMITS_SECTION"
        REPORT_CONTENT+="\n"
    fi
fi

if [ -n "$REPORT_CONTENT" ]; then
    echo -e "${REPORT_CONTENT%\\n}"
fi

# Summary
total=$((authored_count + review_count + commit_total_count + merged_resolution_count))
if [ "$total" -eq 0 ]; then
    echo -e "${YELLOW}No GitHub activity found for ${DATE_LABEL}${NC}"
else
    if [ "$merged_resolution_count" -gt 0 ]; then
        echo -e "${GREEN}Total: ${authored_count} PRs created, ${review_count} PRs reviewed/commented, ${commit_total_count} commits, ${merged_resolution_count} merged PR resolutions${NC}"
    else
        echo -e "${GREEN}Total: ${authored_count} PRs created, ${review_count} PRs reviewed/commented, ${commit_total_count} commits${NC}"
    fi
    
    # Show breakdown if we have both reviews and comments
    reviewed_count=$(jq 'length' "$TEMP_DIR/reviewed.json")
    commented_only_count=$(jq 'length' "$TEMP_DIR/commented_only.json")
    if [ "$commented_only_count" -gt 0 ] && [ "$reviewed_count" -gt 0 ]; then
        echo -e "${CYAN}  (${reviewed_count} formal reviews, ${commented_only_count} comment-only interactions)${NC}"
    fi
    
    # Copy to clipboard if available
    if command -v pbcopy &> /dev/null && [ -n "$REPORT_CONTENT" ]; then
        echo -n -e "${REPORT_CONTENT%\\n}" | pbcopy
        echo -e "\n${YELLOW}✓ Report copied to clipboard!${NC}"
    fi
fi

# Tips
echo -e "\n${PURPLE}Tips:${NC}"
echo -e "  • No date gives the previous working day: ${BLUE}./$(basename "$0")${NC}"
echo -e "  • Dates: ${BLUE}2025-06-18${NC}, ${BLUE}18-06-2025${NC}, ${BLUE}today${NC} or ${BLUE}yesterday${NC}. Friday to Sunday can expand to a range from Friday"
echo -e "  • ${BLUE}--resolve-linear${NC} adds Linear issue titles (needs LINEAR_API_KEY)"
echo -e "  • ${BLUE}--no-linear-links${NC} shows plain ticket IDs, ${BLUE}--linear-urls${NC} shows full Linear URLs"
echo -e "  • ${BLUE}--repos=\"owner/a owner/b\"${NC} sets the repositories for one run, ${BLUE}--full${NC} uses GITHUB_REPOS_FULL"
echo -e "  • ${BLUE}--github-scan${NC} ignores the activity database and scans all branches on GitHub"
echo -e "  • See README.md for details"
