---
name: ask-async
description: Ask the user a question WITHOUT stopping your work (claude-central sessions only, needs $CENTRAL_ASK_URL). Use whenever you want a decision, preference or piece of info from the user but can keep going with other parts of the task meanwhile, or when the user asks you to ask async / in the background. The answer arrives later as a user message. If you truly cannot continue without the answer, use AskUserQuestion instead.
---

# ask-async

Posts questions to the user's phone. They show up in the claude-central app like
AskUserQuestion (one after the other, with a notification and a counter), and you
keep working right away.

Only works inside a claude-central session: check that `$CENTRAL_ASK_URL` is set.
If it is not, fall back to AskUserQuestion.

## Ask

Same question format as AskUserQuestion (1-4 questions, 2-4 options each, the user
can always type their own answer):

```bash
curl -sk -X POST "$CENTRAL_ASK_URL" \
  -H "Authorization: Bearer $CENTRAL_ASK_TOKEN" -H 'content-type: application/json' \
  -d @- <<'EOF'
{"questions": [{
  "question": "Should the export also include archived rows?",
  "header": "Export",
  "multiSelect": false,
  "options": [
    {"label": "Yes", "description": "All rows, archived ones marked"},
    {"label": "No", "description": "Only active rows"}
  ]
}]}
EOF
```

The reply is `{"id": "q42", "open": 1, ...}`. Remember the id and what depends on it.

## Then

- Do NOT wait, sleep or poll. Carry on with everything that does not depend on the answer.
- Where something depends on it, pick a sensible default for now or leave it for last,
  and say so briefly in your final message.
- The answer comes in as a user message starting with
  `[Answer to your async question q42]` followed by `Q:` / `A:` lines,
  possibly while you are still working. Apply it then (adjust what you did with the default).
- `[Async question q42 was skipped ...]` means: decide yourself.
- Do not ask the same thing twice. Group related questions into one call.
