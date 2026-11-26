# Geekbot report formatting: working journal

This journal records the fix for broken report formatting in Geekbot standup posts. It is temporary. Move the result into durable docs and remove this folder after the fix is verified in a real standup.

## Current agreement

- **Cause:** Slack converts a pasted markdown list into a separate list block. Geekbot joins these blocks with a space when it posts the answer to the standup channel. Section breaks are lost.
- **Fix:** The report text uses plain headers that end with a colon (`Pull Requests Created:`) and literal `•` and `◦` bullets. Links stay as markdown links.
- **Scope:** The fix is in the report text. The terminal output and the clipboard get the same text.
- **Docs:** README section "Slack and Geekbot Formatting" and AGENTS.md pitfall 9 record the case.

## Open questions

- **Q1.** Does the Geekbot post in the standup channel keep the line breaks with the new format? The developer tests this at the next standup.

## Sessions

### S1 — 2026-11-26

#### Prompt (raw)

> We use geekbot for reports and for some reason current reports when I copy and paste them don't format ok (when pasted irectly in slack, format is OK)

> sorry continue, btw link for malformed message is here [Slack permalink to the 2026-11-18 Geekbot post, removed because this repository is public] it was done via that geekbot

> it seems geekbot got something messed tbh

> btw it is not clipboard problem, I can copy paste it from the terminal and it will be same

> document this case and bug (geekbot usage etc)

> for now commit it all and push, will test it next time. use journal flow to document what we were solving and then commit and push it too

#### Questions and answers

No questions were asked in this session.

#### Notes

- Geekbot flow: Geekbot asks the standup questions in a Slack DM. The developer pastes the report as the answer. Geekbot posts all answers to the standup channel.
- Evidence from Slack:
  - 2026-10-27: the report with markdown lists posted correctly.
  - 2026-11-18: the DM answer looked correct, but the channel post had lines like `### Pull Requests Created • <PR #100> …` and `<PR #102> ###  Code Reviews & Comments • …`.
  - The lines inside one list stayed correct. Only the breaks between blocks were lost.
- The script did not change between these dates (last change 2026-10-01). Thus Slack or Geekbot changed the behavior.
- The markdown report format came from commit `b845c3c` (2026-05-05, "copy markdown report for slack conversion").
- First attempt: change only the clipboard copy with `sed`. The developer said that a copy from the terminal has the same problem. The fix moved to the report text in `github-daily-report.sh`.
- Found a hidden bug: the terminal display loop read the report as one line, because the text holds literal `\n` escapes. It printed correctly only because the report started with `###`, which sent it through the `echo -e` branch. The display is now a plain `echo -e`. Section headers are no longer blue.
- Tests: updated the clipboard and merged-PR fallback expectations in `test-github-daily-report.sh`. All 23 tests pass.
- A real run for 2026-11-25 showed the `Header:` and `•` format in the terminal and in the clipboard.
