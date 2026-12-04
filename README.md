# GitHub Daily Activity Report Generator

This repository contains a Bash script that builds a daily GitHub activity summary from the GitHub CLI. It reports PRs you opened, PRs you reviewed or commented on, and commit or merge-resolution work tied to branches and Linear tickets.

## What It Does

- Collects PRs authored by the current authenticated GitHub user
- Collects PRs where the current user submitted a formal review
- Collects PRs where the current user only commented
- Collects commits authored by the current user within the report date range
- Falls back to merged PR commit history so resolved subtasks still appear after branch cleanup
- Deduplicates activity across sections so the same PR is not repeated unnecessarily
- Extracts `CHE-1234` style Linear ticket IDs from branch names, PR titles, commit headlines, and commit bodies
- Outputs plain Linear ticket IDs (for example `CHE-123`) by default. `--linear-urls` outputs full Linear URLs. `--resolve-linear` outputs Markdown links and can fetch issue titles
- Copies the markdown report to the macOS clipboard when `pbcopy` is available

## Requirements

- `bash`
- `gh`
- `jq`
- `curl` when using `--resolve-linear` with `LINEAR_API_KEY`
- `pbcopy` for clipboard copy on macOS only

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

Output full Linear URLs instead of ticket IDs:

```bash
./github-daily-report.sh --linear-urls 2025-06-18
```

Resolve Linear tickets into Markdown links:

```bash
./github-daily-report.sh --resolve-linear 2025-06-18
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

The Linear workspace slug for ticket URLs, as in `https://linear.app/<workspace>/issue/ABC-1`. Required only with `--linear-urls` or `--resolve-linear`.

### `LOOKBACK_DAYS`

How far back to search for candidate reviewed or commented PRs before filtering them to the target date range. Default: `3`.

```bash
export LOOKBACK_DAYS=7
./github-daily-report.sh 2025-06-18
```

### `LINEAR_API_KEY`

With `--resolve-linear`, the script queries the Linear GraphQL API for issue titles. Without that flag, it emits plain ticket IDs and does not call the Linear API. Ticket IDs must match `^CHE(V4)?-[0-9]+$`.

```bash
export LINEAR_API_KEY="your-linear-api-key"
./github-daily-report.sh --resolve-linear
```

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
• CHE-123 - feat: add new feature [PR #123](https://github.com/test/repo/pull/123)

Code Reviews & Comments:
• [PR #125: chore: update deps](https://github.com/test/repo/pull/125) by @otheruser

Commits, Merges, Resolutions:
• CHE-1961 - development on `feature/main-task` (2 commits) [PR #124](https://github.com/test/repo/pull/124)
  related:
    ◦ CHE-123
```

The terminal and the clipboard get the same report text. See [Slack and Geekbot Formatting](#slack-and-geekbot-formatting) for the reason of this format.

Use `--linear-urls` to show full Linear URLs, for example `https://linear.app/example/issue/CHE-123`.

Use `--resolve-linear` to show Markdown ticket links. When `LINEAR_API_KEY` is set, those links include the Linear issue title. When you give both flags, `--resolve-linear` wins.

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

## Testing

Run the test suite with:

```bash
./test-github-daily-report.sh
```

## Notes

- The script uses `gh api user` to identify the current GitHub user
- There is no built-in `--help` flag
- Clipboard copy happens only when `pbcopy` is installed and the report is non-empty
- With `--linear-urls` or `--resolve-linear`, Linear URLs are generated against `https://linear.app/<LINEAR_WORKSPACE>/issue/<ticket-id>`
