# astral-plugins

Third-party astral plugin repository.

| Plugin | Description |
| --- | --- |
| BetterBanReasons | Create custom reasons to pick from when you ban someone, each with its own message auto-delete duration. |
| MarkAllAsRead | Adds a Read all button to the top of your server list that marks every channel in every server as read. |

## Add to astral

Open this link on your device with astral installed:

`astral://repo/add?url=https%3A%2F%2Fraw.githubusercontent.com%2FVanitywya%2Fastral-plugins%2Fmain%2Findex.toml&key=O1vP8MAke8ftsmu2A90dH0O404h8VT1wkid9rVS4o%2Bo%3D&name=Vanity%27s%20Plugins`

Public signing key: `repo-signing.pub`

## Updating a plugin

Signatures hash exact file bytes, so files must stay LF (`.gitattributes` turns off line-ending conversion).

1. Edit the plugin, bump `version` in its `manifest.toml` **and** in `index.toml`.
2. Re-sign: `astral-signer sign . --key <path>/repo-signing.pem` (or `astral-dev sign --key <pem> .`).
3. Commit and push `signature`, `index.toml` and `index.toml.sig` with the change.
