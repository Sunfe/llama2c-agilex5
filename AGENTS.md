# AGENTS.md

## Git Contribution Rules

Before committing, run `git status --short --branch` to check the current branch and pending changes.
Stage only files relevant to the current task. Do not include unrelated changes already made by the user.
If a required requirement ID, bug ID, or version number is missing, ask for it first. Do not make one up.

### Commit Messages

Format: `<type>(<scope>): <short description>`. The scope is optional.

- The type must be one of `feat`, `fix`, `docs`, `style`, `refactor`, `test`, or `chore`.
- Keep the short description to 55 characters or fewer and clearly state what changed. If written in English, start with a lowercase letter. Do not end it with a period.
- If detailed description needed, the characters in every line should not exceed 75, and justify the alignment.
- The body and footer are optional. Separate the header, body, and footer with blank lines.
- Use ticket references in the footer as appropriate: `Relates to REQ-2024001`, `Closes BUG-2024058`, or `Fixes #123`. Do not invent ticket IDs or mark a ticket as closed if the commit only relates to it.

Example:

```text
feat(auth): add SMS verification code validation

Relates to REQ-2024001
```

### Git Operation Permissions

If the task only asks for code changes, report the suggested branch name, merge target, and commit message when finished. Do not commit.
Only commit, push, or merge when the user explicitly requests that operation. Permission to commit does not imply permission to push.