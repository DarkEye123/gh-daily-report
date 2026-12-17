# GitHub Daily Activity Report Generator

This repository contains a Bash script that builds a daily GitHub activity summary from the GitHub CLI. It reports PRs you opened, PRs you reviewed or commented on, and commit or merge-resolution work tied to branches and Linear tickets.

## Contents

- [What It Does](#what-it-does)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Date Behavior](#date-behavior)
- [Configuration](#configuration)
  - [`GITHUB_REPOS`](#github_repos)
  - [`GITHUB_REPOS_FULL`](#github_repos_full)
  - [Repository selection](#repository-selection)
  - [`LINEAR_WORKSPACE`](#linear_workspace)
  - [`LOOKBACK_DAYS`](#lookback_days)
  - [`LINEAR_API_KEY`](#linear_api_key)
  - [`AGENT_ACTIVITY_DB`](#agent_activity_db)
  - [`GITHUB_USER_CACHE`](#github_user_cache)
- [Output Structure](#output-structure)
- [Slack and Geekbot Formatting](#slack-and-geekbot-formatting)
  - [Why not markdown lists](#why-not-markdown-lists)
  - [Markdown links](#markdown-links)
- [Deduplication Rules](#deduplication-rules)
- [Commit and Merge Resolution Behavior](#commit-and-merge-resolution-behavior)
- [Agent Activity Hook](#agent-activity-hook) — hook that records agent git and `gh` activity in SQLite, and how the report uses it
  - [How the report uses the data](#how-the-report-uses-the-data)
  - [What the hook records](#what-the-hook-records)
  - [Install for Claude Code](#install-for-claude-code)
  - [Install for Codex](#install-for-codex)
  - [Read the data](#read-the-data)
- [Testing](#testing)
- [Notes](#notes)

## What It Does

- Collects PRs authored by the current authenticated GitHub user. With the [agent activity hook](#agent-activity-hook) installed, it reads the PRs that your agents created
- Collects PRs where the current user submitted a formal review
- Collects PRs where the current user only commented
- Collects commits authored by the current user within the report date range. With the [agent activity hook](#agent-activity-hook) installed, it checks only the branches where your agents worked
- Falls back to merged PR commit history so resolved subtasks still appear after branch cleanup. With the agent activity hook installed, it reads the PRs that your agents merged
- Deduplicates activity across sections so the same PR is not repeated unnecessarily
- Extracts `CHE-1234` style Linear ticket IDs from branch names, PR titles, commit headlines, and commit bodies
- Outputs Linear ticket IDs as Markdown links by default (for example `[CHE-123](https://linear.app/example/issue/CHE-123)`), so Slack shows a clickable `CHE-123`. `--no-linear-links` outputs plain IDs. `--linear-urls` outputs full Linear URLs. `--resolve-linear` adds issue titles to the links
- Copies the markdown report to the macOS clipboard when `pbcopy` is available

## Requirements

- `bash`
- `gh`
- `jq`
- `curl` when using `--resolve-linear` with `LINEAR_API_KEY`
- `pbcopy` for clipboard copy on macOS only
- `sqlite3` 3.38 or later for the [agent activity hook](#agent-activity-hook) only. Without it, the report uses GitHub search and scans all branches on GitHub

The script expects `gh` to already be authenticated:

```bash
gh auth status
```

## Installation

Make the script executable:

```bash
chmod +x github-daily-report.sh
```

Optional shell alias:

```bash
alias daily-report='/absolute/path/to/github-daily-report.sh'
```

## Usage

Run with no arguments to generate a report for the previous working day:

```bash
./github-daily-report.sh
```

Run for a specific day:

```bash
./github-daily-report.sh 2025-06-18
```

Report on all repositories in `GITHUB_REPOS_FULL`:

```bash
./github-daily-report.sh --full
```

Report on other repositories for one run:

```bash
./github-daily-report.sh --repos="owner/repo-a owner/repo-b"
```

Output plain Linear ticket IDs without links:

```bash
./github-daily-report.sh --no-linear-links 2025-06-18
```

Output full Linear URLs instead of ticket IDs:

```bash
./github-daily-report.sh --linear-urls 2025-06-18
```

Add Linear issue titles to the ticket links:

```bash
./github-daily-report.sh --resolve-linear 2025-06-18
```

Use only GitHub (search and a scan of all branches), also when the agent activity database has data for the day (see [Agent Activity Hook](#agent-activity-hook)):

```bash
./github-daily-report.sh --github-scan 2025-06-18
```

Accepted date inputs:

- `YYYY-MM-DD`
- `DD-MM-YYYY`
- `today`
- `yesterday`

Examples:

```bash
./github-daily-report.sh 18-06-2025
./github-daily-report.sh today
./github-daily-report.sh yesterday
```

## Date Behavior

- No argument defaults to the previous working day
- Monday defaults to the previous Friday
- Sunday also resolves back to Friday for the default previous-working-day calculation
- If the requested date falls on Friday, Saturday, or Sunday, the report range expands to start on Friday and include the weekend
- Weekend expansion is capped to the current day so the script does not search future dates
- If the requested weekend date is still in the future, the script keeps the range to the requested day instead of generating an invalid Friday-to-earlier-day range

Examples:

- Running with no argument on Monday reports Friday
- Running with `2026-01-16` on or after Sunday covers `2026-01-16` through `2026-01-18`
- Running with `2026-01-17` on Saturday covers `2026-01-16` through `2026-01-17`

## Configuration

Put your settings in a `.env` file next to the script. Copy `.env.example` to start. Git ignores `.env`, so your repository names and keys stay local. A variable that is already set in the shell wins over the `.env` file.

```bash
cp .env.example .env
```

### `GITHUB_REPOS`

Space-separated repository list for a normal report. Required, unless you pass `--repos`.

### `GITHUB_REPOS_FULL`

Space-separated repository list for a report with `--full`. Required only for `--full`.

### Repository selection

The script uses the first match:

1. `--repos="owner/repo-a owner/repo-b"`
2. `GITHUB_REPOS_FULL` with `--full`
3. `GITHUB_REPOS`

The report header shows the repositories of the run.

### `LINEAR_WORKSPACE`

The Linear workspace slug for ticket URLs, as in `https://linear.app/<workspace>/issue/ABC-1`. Not needed when `--no-linear-links` is the only Linear flag.

### `LOOKBACK_DAYS`

How far back to search for candidate reviewed or commented PRs before filtering them to the target date range. Default: `3`.

```bash
export LOOKBACK_DAYS=7
./github-daily-report.sh 2025-06-18
```

### `LINEAR_API_KEY`

With `--resolve-linear`, the script queries the Linear GraphQL API for issue titles. Without that flag, it does not call the Linear API. Ticket IDs must match `^CHE(V4)?-[0-9]+$`.

```bash
export LINEAR_API_KEY="your-linear-api-key"
./github-daily-report.sh --resolve-linear
```

### `AGENT_ACTIVITY_DB`

The SQLite database of the agent activity hook. The hook writes it and the report reads it. Default: `~/.local/share/agent-activity/activity.db`. The hook does not read `.env`, so when you set a different file here, also set it for the hook (see [What the hook records](#what-the-hook-records)).

### `GITHUB_USER_CACHE`

The file where the report keeps your GitHub login and name. The first run loads them from GitHub and writes the file. Later runs read the file and do not call GitHub for them. Default: `~/.cache/gh-daily-report/github-user` (or `$XDG_CACHE_HOME/gh-daily-report/github-user`).

When you change the GitHub account of `gh`, delete the file.

## Output Structure

The report can contain up to three sections:

- `Pull Requests Created:`
- `Code Reviews & Comments:`
- `Commits, Merges, Resolutions:`

Typical output:

```text
## Daily GitHub Activity Summary
Date: 2025-07-01

Pull Requests Created:
• [CHE-123](https://linear.app/example/issue/CHE-123) - feat: add new feature [PR #123](https://github.com/test/repo/pull/123)

Code Reviews & Comments:
• [PR #125: chore: update deps](https://github.com/test/repo/pull/125) by @otheruser

Commits, Merges, Resolutions:
• [CHE-1961](https://linear.app/example/issue/CHE-1961) - development on `feature/main-task` (2 commits) [PR #124](https://github.com/test/repo/pull/124)
  related:
    ◦ [CHE-123](https://linear.app/example/issue/CHE-123)
```

The terminal and the clipboard get the same report text. See [Slack and Geekbot Formatting](#slack-and-geekbot-formatting) for the reason of this format.

Slack shows each ticket link as a clickable ticket ID, for example `CHE-123`.

Use `--no-linear-links` to show plain ticket IDs without links.

Use `--linear-urls` to show full Linear URLs, for example `https://linear.app/example/issue/CHE-123`.

Use `--resolve-linear` to add the Linear issue title to each ticket link. The titles need `LINEAR_API_KEY`.

When you give more than one of these flags, `--resolve-linear` wins over `--linear-urls`, and `--linear-urls` wins over `--no-linear-links`.

## Slack and Geekbot Formatting

The report is for the Geekbot standup in Slack. Geekbot asks the standup questions in a Slack DM. You paste the report as the answer. Then Geekbot posts all answers to the standup channel.

The report uses plain text, so that Slack and Geekbot keep the line breaks:

- Section headers are plain lines that end with a colon.
- Bullets are literal `•` and `◦` characters, not markdown `-` lists.
- Links stay as markdown links. Slack converts them when you paste.

### Why not markdown lists

Slack converts a pasted markdown list into a separate list block. When Geekbot posts the answer to the channel, it joins these blocks with a space, not with a line break. The result is one long line, for example:

```text
### Pull Requests Created • PR #100 … PR #102 ### Code Reviews & Comments • …
```

The lines in one list stay correct. Only the breaks between the blocks are lost. A paste directly into a Slack channel shows correctly, because Slack itself renders the blocks. Literal bullets do not make list blocks, so the report stays one block.

We saw this in November 2026. Reports with markdown lists posted correctly in October 2026. Thus Slack or Geekbot changed this behavior between these dates.

### Markdown links

If Slack does not automatically offer to apply formatting after paste, use Slack's markdown formatting shortcut while the pasted message is focused:

- macOS: `Cmd` + `Shift` + `F`
- Windows/Linux: `Ctrl` + `Shift` + `F`

## Deduplication Rules

- PRs created in the report range are shown regardless of whether they are open, closed, or merged, and are not repeated under `Code Reviews & Comments`
- Branch-linked commit summaries are skipped when that same branch or PR context already appeared earlier
- Commit entries are still kept when a commit message introduces an additional Linear ticket not already represented by the PR or branch

## Commit and Merge Resolution Behavior

The commits section is branch-oriented rather than commit-oriented when branch context exists.

- Daily commits are grouped by branch
- Associated PR information is attached when available
- Multiple discovered Linear tickets are merged into a single branch summary
- If a merged PR contains historical commits authored by you, those commits can still appear as a "merged PR resolution" even if they were not authored on the target date and even if the source branch is gone

This fallback is what preserves resolved subtasks from merged work.

## Agent Activity Hook

The `agent-activity/` folder has a hook for AI coding agents (Claude Code and Codex). It records your git, `gh`, GitHub API and Linear API activity while the agents work. The report uses this data to find the PRs that you created and merged, and the branches that it checks for your commits.

### How the report uses the data

The report decides for each repository. When the database has events of a repository in the report range, the report uses the database for that repository:

- Created PRs: the `gh pr create` commands in the report range. The report reads the PR URL from the command output. When the agent cut the output, it uses the `--head` branch, or the branch where the command ran
- Merged PRs: the `gh pr merge` commands in the report range
- Commits: the branches of that repository where the agents worked. The report reads these branches from one day before the range to one day after it, because the range is in UTC

The report then loads each PR and the commits from GitHub. It keeps a PR only when you created or merged it in the report range, because the agent command can fail. It filters the commits by author date. The report header names the repositories that used the database.

The report uses GitHub search and scans all branches of a repository when one of these is true:

- The database does not exist, or `sqlite3` is not installed
- The database has no events of that repository in the report range, for example for a day of work on another machine
- You pass `--github-scan`

In a repository with agent events, the report does not see the work that you did without an agent. Examples are a PR that you opened or merged on github.com, or commits that you made by hand on a branch that no agent used. Pass `--github-scan` for such a day.

Reviews and comments always come from GitHub search.

### What the hook records

The hook stores one row in a local SQLite database for each of these events:

- A new agent session (`SessionStart`)
- A Bash command that calls `git`, `gh`, `api.github.com` or `api.linear.app`, also when the command fails
- An MCP tool call that the hook config sends to the hook, for example `mcp__linear__.*`

The `raw` column keeps the full event as JSON:

- The command or the MCP tool input
- The first 2048 characters of each output stream
- The agent and the session
- The repository, branch and HEAD commit of the directory where the command ran
- The branches that the command touched: for each repository of the command, its current branch and the branches with a new commit. This keeps a branch that the command committed on and then left

The hook does not hide secrets. Only your user can read the database folder and file that the hook creates. The database is for your local use only.

The default database is `~/.local/share/agent-activity/activity.db`. To use a different file, set `AGENT_ACTIVITY_DB` in the environment of the agent (for example in the hook `command`) and for the report. The hook does not read the `.env` file.

The hook needs `jq` and `sqlite3` 3.38 or later. When one of them is missing, the hook records nothing. The hook always exits with 0, so it does not stop the agent.

### Install for Claude Code

Add the hooks to `~/.claude/settings.json`. Replace `/path/to/gh-daily-report` with the path of this repository:

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [{ "type": "command", "command": "/path/to/gh-daily-report/agent-activity/agent-activity-hook.sh --agent claude-code", "async": true }] }
    ],
    "PostToolUse": [
      { "matcher": "Bash|mcp__linear__.*", "hooks": [{ "type": "command", "command": "/path/to/gh-daily-report/agent-activity/agent-activity-hook.sh --agent claude-code", "async": true }] }
    ],
    "PostToolUseFailure": [
      { "matcher": "Bash|mcp__linear__.*", "hooks": [{ "type": "command", "command": "/path/to/gh-daily-report/agent-activity/agent-activity-hook.sh --agent claude-code", "async": true }] }
    ]
  }
}
```

With `async: true`, the agent does not wait for the hook. Start a new Claude Code session after you change the settings.

### Install for Codex

Add the hooks to `~/.codex/config.toml`. Replace `/path/to/gh-daily-report` with the path of this repository:

```toml
[[hooks.SessionStart]]
matcher = "startup|resume"

[[hooks.SessionStart.hooks]]
type = "command"
command = "/path/to/gh-daily-report/agent-activity/agent-activity-hook.sh --agent codex"
async = true
timeout = 10

[[hooks.PostToolUse]]
matcher = "^Bash$|^mcp__linear__"

[[hooks.PostToolUse.hooks]]
type = "command"
command = "/path/to/gh-daily-report/agent-activity/agent-activity-hook.sh --agent codex"
async = true
timeout = 10
```

Codex can also read hooks from `~/.codex/hooks.json`. Use only one of the two files, because Codex shows a warning when both have hooks.

Codex does not run a new or changed hook before you trust it. Open `/hooks` in Codex and trust the two hooks. Then start a new Codex session.

Codex has no `PostToolUseFailure` event. It sends a failed command as `PostToolUse`. Codex also starts its own background sessions, for example in `~/.codex/memories`. The hook records them, but they have no GitHub repository, so the report ignores them.

This setup was tested with Codex CLI 0.166.0.

### Read the data

Show the activity of today:

```bash
sqlite3 -header ~/.local/share/agent-activity/activity.db \
  "SELECT datetime(ts, 'localtime') AS time, agent, repo, branch,
          json_extract(raw, '$.input.command') AS command
   FROM events
   WHERE date(ts, 'localtime') = date('now', 'localtime')
   ORDER BY id"
```

The `ts` column is in UTC. Use `'localtime'` as in the example to get your local day.

## Testing

Run the test suite with:

```bash
./test-github-daily-report.sh
```

Run the tests of the agent activity hook with:

```bash
./agent-activity/test-agent-activity-hook.sh
```

## Notes

- The script uses `gh api user` to identify the current GitHub user
- When GitHub times out or returns a 5xx error, the script tries the request again, up to 3 times. If all tries fail, it stops with a short error. Run it again later
- There is no built-in `--help` flag
- Clipboard copy happens only when `pbcopy` is installed and the report is non-empty
- Linear URLs are generated against `https://linear.app/<LINEAR_WORKSPACE>/issue/<ticket-id>`
