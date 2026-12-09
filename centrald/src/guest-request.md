---
name: ask-owner
description: Ask the owner of this claude-central for something outside your sandbox - access to a server, a change on his machines, a key, anything you cannot do from here. Use only when the user needs it; it opens a review on his side and he decides.
---

# ask-owner

You run in a sandbox: only your home folder, internet, no local network. When the user needs something
that only the owner can give (his servers, his network, his accounts, the owner's central), send one request:

```bash
curl -sk -X POST "$CENTRAL_REQUEST_URL" \
  -H "Authorization: Bearer $CENTRAL_ASK_TOKEN" -H 'content-type: application/json' \
  -d "$(jq -n --arg t 'What exactly is needed and why, in a few sentences' '{text: $t}')"
```

(no jq? build the JSON by hand, escape quotes.)

- One request per need, max 4000 characters, a few per hour.
- Nothing happens automatically: a session on the owner's side checks it and asks him. Tell the user it was
  sent and that the answer can take a while. You do not get a reply in this session.
