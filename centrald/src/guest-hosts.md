---
name: hosts
description: The user's own servers (Hosts page in the app). Use when the user asks to log into, check or change one of their machines by name.
---

# hosts

The user keeps their servers on the Hosts page of tthe owner's central. Each one is a `Host` entry in
`~/.ssh/central_hosts` (pulled into `~/.ssh/config` by an `Include`), so `ssh <name>` just works:

```bash
cat ~/.ssh/central_hosts      # names, addresses, users
ssh <name> 'uptime'
```

- The key is `~/.ssh/id_ed25519`. The server only lets you in once the user ran the command from the Hosts page there
  (it adds the public key to `~/.ssh/authorized_keys`). "Permission denied (publickey)": tell the user to run it.
- Do not edit `central_hosts` yourself, the Hosts page rewrites it. Other entries go into `~/.ssh/config` below the Include.
- Before changing something on a server (restart, delete, install), say what you are about to do.
