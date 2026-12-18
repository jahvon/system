An independent reviewer checked your change for {{TICKET}} and found problems. Its findings:

{{FINDINGS}}

For every blocking finding, either fix it (full local validation passing again; nothing is pushed
yet, so fold the fix into your existing commits with an amend or a fixup and autosquash rather than
adding commits) or, if you are confident the reviewer is wrong, leave the code and explain why. Minor findings
are your call. Then add a `## Review notes` section to the end of {{BODY_FILE}}, one bullet per
finding: fixed in <short sha>, or not changed and why. Same rules as before: no push, no PR, no
ship, no release or tag.

Return outcome `ready` or `failed`, whether the change is now user-facing and why, and a two-line
summary.
