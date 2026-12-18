The second independent review of {{TICKET}} still failed, so this ticket goes to Jahvon instead of
another round. Its findings:

{{FINDINGS}}

1. Keep {{BODY_FILE}} to what a reviewer needs; add one line that the PR waits on open questions
   in {{TICKET}}. The findings and questions themselves go on the ticket, not GitHub.
2. Open the PR as a draft without merging, so Jahvon can see the work:
   `flow exec system/git:ship -- --title='<title from the first line of {{BODY_FILE}}>'
   --body-file={{BODY_FILE}} --timeout=1` (strip the title comment line first). Exit 0 or 4 are fine.
   Never pass --merge or --authorization, never tag or release.
3. On the ticket: link the PR (save_issue links, title "PR #<n>"), add the label "needs-decision"
   {{UF_LABEL}}, move it to "In Review", and comment the unresolved findings, what each
   review round raised and how you answered, and numbered questions, each with your recommended
   default. End the comment with: to hand it back, answer here, remove
   needs-decision and move the ticket to Todo. Start every Linear comment with `**Agent:**`.

Return outcome `needs-decision`, the PR URL, and a two-line summary.
