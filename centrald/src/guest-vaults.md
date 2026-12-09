---
name: vaults
description: The user's own file-reptile vaults (file server). Use when the user wants files from or into his vaults, or asks what is in them.
---

# vaults

`frv` reaches only this user's own vaults on file-reptile (http://fileserver.lan), token comes from the environment.

```bash
frv vaults                  # list (id + name)
frv new <name>              # create a vault
frv ls <vault> [dir]        # vault = id or name
frv get <vault> <path> [out]
frv put <vault> <file> [dir]
frv mkdir <vault> <dir>
frv rm <vault> <path>       # trash, 30 days
```

"no FR_TOKEN" = file-reptile is not switched on for this account yet, use ask-owner.

A vault the user made in the app only opens here if he switched on "claude-central" for it (vault settings in the browser). "vault unknown" = switch is off, tell him. Vaults made with `frv new` have it on.
