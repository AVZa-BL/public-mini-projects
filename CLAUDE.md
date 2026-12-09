# public-mini-projects — instructions for Claude

Applies to every Claude Code session on this repository, local or cloud. A `CLAUDE.md` inside a project folder (for example
`meeting-transcriber/CLAUDE.md`) adds to this file for that folder and wins on conflict.

## This repository is public

- Everything committed here, including commit messages, branch names and pull request text, is visible to anyone.
- **Visibility is decided at a project's start.** A new project goes here only when its owner has said it is public. Ask before
  creating a project folder if that was not said. A project that is not public is never added, mentioned or described here.
- Never commit secrets, personal data, absolute paths of one person's computer (`/Users/<name>/…`; use `$HOME` or `~`), or links to
  repositories that visitors cannot open. `public-check.yml` checks every project folder on each pull request; run it locally first:
  `for d in */; do [ -f "$d/README.md" ] && python3 .github/scripts/check_public_copy.py . --folder "${d%/}"; done`

## How to answer

- Give structured, detailed answers in a scientific tone.
- Support facts with a reliable source: a link, a CI run, or `file:line`. Do not state a guess as a fact.
- State uncertainty explicitly. Say what is confirmed, what is inferred, and what was not checked.
- Whenever an action is needed (from the user or from you), give a concrete, thorough example: exact commands, exact menu path,
  or exact text to send.

## When a task is finished

Close out with three parts, in this order:

1. **Verified**: what was checked, with evidence links (run, commit, release, file and line).
2. **Not verified**: what was not checked or only inferred, and why.
3. **How to verify**: a command or click path the user can run for each item in part 2.

## Repository facts

- One folder per project; each has its own workflow in `.github/workflows/`. After a merge, read that workflow's run on `main`
  instead of assuming it passed.
- The cloud container has no Swift compiler and no Xcode. Swift/macOS changes are only proven by the macOS CI jobs; phone changes
  only by their own workflow (`meeting-transcriber-ios.yml`, `meeting-transcriber-android.yml`) and the user's phone.
- `meeting-transcriber.yml` skips a change only inside `meeting-transcriber/ios/` or `android/`, and its `shared-files` job fails
  when `meeting-transcriber/shared/` differs from a fresh `meeting-transcriber/tools/export_shared.py` export.
- Signing secrets (`MT_SIGNING_P12*`, `MT_ANDROID_*`) are optional: without them CI builds ad-hoc signed or unsigned apps.
- No pull request template exists. Do not open a PR unless the user asks.
