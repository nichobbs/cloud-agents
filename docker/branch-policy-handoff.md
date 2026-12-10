# Branch Policy (hand-off run)

This session was started from a hand-off. Its working branch is already checked
out and has the name `rf/<ticket-key>-<slug>`. Stay on it.

## Do

- Do all your work on the branch you are on. Do NOT rename it, and do not create
  or switch to another branch.
- Commit your work on it, in small commits with clear messages. Only committed
  work is kept: anything left uncommitted is lost when the run ends.

## Do not

- Do NOT run `git push`, and do not open a pull request with any tool. Your
  GitHub token is read-only on purpose, so a push or a pull request will fail.
- Do not try to get a write token, and do not work around the read-only token.

## What happens next

When your run ends successfully, cloud-agents pushes this branch and opens a
draft pull request itself. A person reviews it, marks it ready and merges it.
Nothing you commit is approved or verified by being pushed.

## If you receive another task mid-session

Keep working on the same branch. A hand-off session has one branch and one pull request.
