An independent reviewer checked your change for {{TICKET}} and found problems. Its findings:

{{FINDINGS}}

For every blocking finding, either fix it (full local validation passing again; nothing is pushed
yet, so fold the fix into your existing commits with an amend or a fixup and autosquash rather than
adding commits) or, if you are confident the reviewer is wrong, leave the code and explain why. Minor findings
are your call. Record the exchange on the Linear ticket, not on GitHub: one comment with the
reviewer's findings and, for each, fixed (and how) or not changed and why. Also write the same
per-finding answers to {{BODY_FILE}}.review so the second reviewer can read them; that file never
goes to GitHub. Update {{BODY_FILE}} only if what the PR delivers changed. Same rules as before: no push, no PR, no
ship, no release or tag.

Return outcome `ready` or `failed`, whether the change is now user-facing and why, and a two-line
summary.
