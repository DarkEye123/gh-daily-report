# AGENTS.md

This file provides guidance to Agents (claude.ai/code, codex cli) when working with code in this repository.

## Project Overview

This is a GitHub Daily Activity Report Generator that creates summaries of PRs authored, reviewed, and commented on, with Linear ticket integration.

### Recent Major Refactoring (July 2025)

The script underwent significant refactoring to add:

1. **Deduplication Logic** - PRs mentioned in upper sections won't repeat in lower sections
2. **Enhanced Date Handling** - Supports Slovak format (DD-MM-YYYY), "today", "yesterday" keywords
3. **Weekend Range Expansion** - Friday, Saturday, and Sunday reports can expand to a Friday-based range capped to today
4. **Merged PR Resolution Fallback** - Historical authored commits from merged PRs are preserved when source branches are gone
5. **Comprehensive Test Suite** - With mocked GitHub API responses

### Key Implementation Details

#### Deduplication System

- Uses string-based tracking (not associative arrays) for bash 3.x compatibility
- Tracks PR numbers, URLs, and branches with delimiter-based matching
- Cascading exclusion: Opened PRs → Code Reviews → Commits
- Initialize tracking strings with delimiters: `SEEN_PR_NUMBERS="|"`

#### Date Handling

- Date utilities in `lib/date-utils.sh`
- Supports formats: YYYY-MM-DD, DD-MM-YYYY, "today", "yesterday"
- Empty input defaults to previous working day
- Monday defaults to previous Friday
- Friday/Saturday/Sunday requests can expand to a Friday-based range
- Expanded weekend ranges are capped to today and guarded against invalid future-date reversal
- Robust error handling for date command failures

#### Commit and Merge Resolution Handling

- Daily commits are grouped by branch when branch context exists
- Commit ticket extraction prefers commit text before PR title or branch name
- The commit grouping reads all commits with one `jq` call. To read the commit fields and to merge a commit into its group, do not start `jq`, `grep` or `cut` for each commit. With about 100 commits of a merged PR, that took about 12 s. The `ticket` function in that `jq` call uses the regex of `extract_linear_ticket`, so change the two together
- Historical authored commits from merged PRs are used as a fallback source for resolved subtasks
- Commit summaries can still be shown when they introduce additional Linear ticket context
- Commit discovery must list all branches. The GitHub `refs` order `TAG_COMMIT_DATE` does not sort branches by commit date, so you cannot stop at the first old branch
- The per-PR and per-branch GitHub calls run in parallel through `start_background_job`, in batches of 8. Each job writes only its own payload file. Merge the payloads into the result files one at a time after the `wait`, because that merge is a read-modify-write step

#### Agent Activity Hook

- `agent-activity/agent-activity-hook.sh` is a Claude Code and Codex hook. The report reads its database to find the created PRs, the merged PRs and the branches for commit discovery. Both scripts depend on the `events` table, its generated `ts`, `repo` and `branch` columns, and the `touched` array, the `input.command` and the `output` in `raw`, so keep them in step
- The report decides between the database and GitHub search with the full branch scan for each repository, from the events of that repository in the exact report range. Do not decide it for all repositories at once: an event of another repository, or a `SessionStart` outside a repository, would then turn off the scan where the database has no data. Do not use the branch window (one day wider on each side) to decide it either: an event of the next day would turn off the scan for a day that the database does not cover
- The branch of the last step is not enough. A command can commit on a branch and leave it, or work in several repositories. The hook adds `touched`: for each directory of the command, the repository's current branch and its local branches with a commit newer than the command (`committerdate`). Refs are shared between worktrees, so this also finds a commit in a sibling worktree that the `cwd` rule below misses
- `ts` is fixed-format UTC text. Compare it as text, not with `julianday(ts)`, so that SQLite can use the `events_ts` index
- The activity tests create their database with the hook, so they also check the shared schema
- The hook must always exit 0 and must not use `set -e`. A failing hook shows errors in the agent session
- The `cd` parsing first blanks heredoc bodies and masks the separators inside quotes, so a commit message with `; cd /tmp` is not a `cd`. A step to a directory that does not exist is skipped, and the last existing directory stays
- Claude Code (tested on 2.1.348) puts a `cd` inside its working directories into the hook `cwd`. After a `cd` outside them, `cwd` goes back to the session start directory, and `git -C` never changes `cwd`. This is why the hook applies a relative `cd` only after an absolute `cd` in the same command. Applying it always gives the wrong directory for `cd ..`
- Codex sends `turn_id` where Claude Code sends `prompt_id`, and its `tool_response` can be a string. The hook stores both as `turn_id` and `output.text`
- The table columns are generated from the `raw` JSON column. `CREATE TABLE IF NOT EXISTS` does not change a table that exists, so a new column needs a migration for existing databases
- Parallel hooks write at the same time. The busy timeout of `sqlite3` keeps every row; the parallel test fails without it

#### Security Considerations

- Linear ticket IDs must be validated with regex `^CHE(V4)?-[0-9]+$`
- All variables must be properly quoted
- Error messages should not expose sensitive information
- The repository is public. Do not commit organization values: repository names, the Linear workspace, Slack links or colleague logins. They go in the git-ignored `.env`. Tests and docs use neutral values (`test/repo`, `example`, `otheruser`)
- The test suite sets `REPORT_ENV_FILE=/dev/null`, its own `GITHUB_REPOS` and `LINEAR_WORKSPACE`, an `AGENT_ACTIVITY_DB` that does not exist and its own `GITHUB_USER_CACHE`, so the developer's `.env`, activity database and cached GitHub user do not change test results. When you add a required setting, export a test value for it at the top of `test-github-daily-report.sh`

## Truthfulness Framework

### What You MUST Do:

- Use Read/Grep/Glob tools to verify file existence before claiming they exist
- Copy exact code snippets from files, never paraphrase or recreate from memory
- Run commands to check actual state (git status, ls, etc.)
- Say "I need to check" or "I cannot verify" when uncertain
- Document exact error messages, not summaries
- Test commands before presenting them as solutions

### What You MUST NOT Do:

- Write "the file probably contains" or "it should have"
- Create example code that "would work" without testing
- Assume file locations or function names exist
- Hide failures or errors to appear competent
- Continue when core requirements are unclear
- Provide untested solutions

### Escalation Examples:

- "I found multiple implementations and need guidance on which approach to use"
- "The script is failing with this specific error: [exact error]"
- "I cannot find the file mentioned in the requirements"
- "Two approaches are possible, and I need a decision on direction"

## Code Review Process

When performing code reviews:

- **Check for HANDOVER.md** - If present at top level, read it first for additional context
- **Check Linear issues** - If Linear MCP server is set up, load any referenced Linear issues for context
- **Create summary** - Always create a detailed summary in `code-review.md` file
- **Key review areas**:
  - Shell script best practices and error handling
  - Security considerations (no exposed tokens/secrets)
  - Cross-platform compatibility issues
  - Performance for large data sets
  - Error messages clarity and user experience

### Processing Code Review Feedback

When instructed to process feedback from a code review:

- **Read code-review.md first** - This file is a requirement for code review feedback processing
- **Check for HANDOVER.md** - If present at top level, read it for additional context
- **Apply feedback systematically** - Address each point from the code review
- **Verify changes** - Ensure all feedback has been properly addressed
- **Test thoroughly** - Run the script with various inputs to verify fixes

### Self-Review Process (cloop)

When the self-review process is triggered:

- **Follow the state machine exactly** - Do not skip states or exit prematurely
- **Loop until approval** - Continue the review cycle until BOTH code reviewer and decision helper give APPROVED verdicts
- **Automatic progression** - After implementing fixes, automatically trigger the next review iteration without waiting for prompts
- **State transitions**:
  - After IMPLEMENT_SUGGESTIONS → UPDATE_ITERATION_SUMMARY → CHECK_COMPLETION
  - If either verdict is NEEDS_REVISION → Loop back to SPAWN_CODE_REVIEW
  - Only exit when both verdicts are APPROVED
- **Never create summary/conclusion** until the loop completes with approvals

## Code Style Guidelines

### Shell Scripts

- Use `set -e` for error handling
- Add descriptive comments for complex logic
- Use meaningful variable names
- Quote variables properly: `"$var"` not `$var`
- Check command availability before use
- Provide helpful error messages

### Comments Policy

- **Avoid unnecessary comments** - Code should be self-describing through good naming
- **No trivial comments** - Don't explain what code obviously does
- **When to comment**: Only for genuinely complex logic that isn't clear from the code itself
- **Before commenting**: Ask yourself if better naming or clearer code structure would eliminate the need

## Git Workflow

### Branch Naming Convention

- Format: `{type}/{description}` or `{type}/{ticket-id}/{description}`
- Valid types: `feat`, `fix`, `chore`, `refactor`, `test`, `docs`
- Keep descriptions short and descriptive

Examples:

- `feat/add-date-range-support`
- `fix/handle-empty-responses`
- `docs/improve-setup-instructions`

### Commit Messages

- Use conventional commits format
- Be specific about what changed and why
- Reference issues when applicable

## Development Best Practices

### Before Making Changes

1. Understand the current implementation
2. Test existing functionality
3. Identify edge cases
4. Plan the approach

### Testing Changes

1. Test with different date formats (YYYY-MM-DD, DD-MM-YYYY, "today", "yesterday")
2. Test with no activity days
3. Test with large result sets
4. Verify clipboard functionality
5. Check error handling
6. Test deduplication logic - ensure PRs don't repeat across sections
7. Test working day calculations and weekend range expansion
8. Test merged PR resolution fallback when source branches are unavailable
9. Test commit ticket extraction from commit message subtasks
10. Run the test suite: `./test-github-daily-report.sh`
11. When you change the agent activity hook, run `./agent-activity/test-agent-activity-hook.sh`

### Compatibility Notes

- **Bash Version**: Must work with bash 3.x (macOS default)
- **No Associative Arrays**: Use string-based tracking instead
- **Date Commands**: Support both GNU date (Linux) and BSD date (macOS)
- **Variable Quoting**: Always quote variables to handle spaces and special characters

### Documentation

- Update README.md when adding features
- Include examples for new functionality
- Document any new dependencies and whether they are optional or conditional
- Keep installation instructions current

## Common Tasks

### Adding New Features

1. Understand current architecture
2. Maintain backward compatibility
3. Follow existing patterns
4. Add appropriate error handling
5. Update documentation
6. Test thoroughly

### Debugging Issues

1. Add debug output (removable with a flag)
2. Check API rate limits
3. Verify authentication status
4. Test with minimal examples
5. Document findings

### Common Pitfalls

1. **Associative Arrays**: Don't use `declare -A` - it's not supported in bash 3.x
2. **Date Parsing**: Always check return codes from date commands
3. **String Matching**: Use delimiters to prevent substring matches (PR #12 vs #123)
4. **Clipboard Output**: Must also implement deduplication in clipboard section
5. **Test Execution**: Tests may hang if output isn't properly handled in subshells
6. **Linear API**: Always validate ticket IDs to prevent GraphQL injection
7. **Weekend Date Ranges**: Friday/Saturday/Sunday inputs may expand to a range instead of staying single-day
8. **Merged PR History**: Resolved work may come from merged PR commit history even when no same-day branch commits exist
9. **GitHub Timeouts**: GitHub can answer with a 5xx error or an HTML timeout page. When the script cannot continue without a `gh` call, run that call through `gh_with_retry`. Without it, `set -e` stops the script and the error can dump the whole page into the terminal. Calls that skip their item on failure do not need it
10. **Report Format**: Do not use markdown lists (`- `) or `###` headers in the report text. Geekbot joins the list blocks that Slack makes from them into one line. See "Slack and Geekbot Formatting" in README.md

## Handover Strategy

When context limits are reached or switching between Claude instances:

1. **Create HANDOVER.md** at the root level
2. **Include specific information**:
   - Current task and its status
   - Files modified with specific changes
   - Commands run and their outputs
   - Any blockers or decisions needed
   - Next steps planned
3. **Update throughout session** - don't wait until the end
4. **Clear after completion** - remove HANDOVER.md when task is done

## Important Reminders

- Do what has been asked; nothing more, nothing less
- NEVER create files unless they're absolutely necessary
- ALWAYS prefer editing existing files to creating new ones
- NEVER proactively create documentation unless explicitly requested
- Test all changes before presenting them
- Be honest about limitations and uncertainties
