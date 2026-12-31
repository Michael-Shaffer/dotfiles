# mcp-local-readonly

Two read-only MCP servers: one for an Obsidian vault, one for an Anki collection.

```
Claude  --JSON-RPC/stdio-->  MCP server  --HTTP+token-->  local API  -->  data
```

The host app must be **running**. Closing Obsidian or Anki produces
connection-refused, not a graceful degrade. That is an accepted tradeoff of
talking to the live app rather than reading its files.

| Server | Reaches | Via | Auth |
|---|---|---|---|
| `obsidian-mcp` | `https://127.0.0.1:27124` | Local REST API plugin | bearer token |
| `anki-mcp` | `http://127.0.0.1:8765` | AnkiConnect add-on (`2055492159`) | none (loopback only) |

## Read-only by construction

Not a config flag. Both underlying APIs grant read **and** write on a single
credential, so the gating happens here, structurally:

- **Obsidian** is REST, so the client only ever issues `GET`. No write, patch,
  append, or delete function exists in `obsidian_mcp/server.py` to call.
  (`search_notes` issues a `POST` because that endpoint takes its query in a
  request body. HTTP method and read/write semantics are separate things.)
- **AnkiConnect** routes every operation through one endpoint, distinguished only
  by an `"action"` string — so there is no verb or path to restrict. Enforcement
  is `_ALLOWED_ACTIONS` in `anki_mcp/server.py`, checked before a request is
  built. Widening what the server can do requires editing that frozenset, which
  keeps the security boundary one line long and reviewable.

Consequence: `tools/list` advertises 6 tools, all reads. A model never sees a
write tool, so it cannot attempt one — and no misread environment variable can
re-enable one.

## Tools

| Server | Tool | Underlying call |
|---|---|---|
| obsidian | `list_notes(folder="")` | `GET /vault/{folder}/` |
| obsidian | `get_note(path)` | `GET /vault/{path}` |
| obsidian | `search_notes(query, context_length=120)` | `POST /search/simple/` |
| anki | `list_decks()` | `deckNames` |
| anki | `search_cards(query, limit=25)` | `findNotes` → `notesInfo` |
| anki | `deck_stats(deck)` | `findCards` |

Kept deliberately small: every tool's name, description, and input schema is
injected into the model's context on **every request**, whether or not it is
used. Tools are cheap to add later and permanently expensive to carry.

## Configuration

| Variable | Default | Notes |
|---|---|---|
| `OBSIDIAN_VAULT_PATH` | — | Vault root. Preferred: supplies both the API key and the TLS certificate. |
| `OBSIDIAN_API_KEY` | — | Override, for when the vault path is unavailable. |
| `OBSIDIAN_BASE_URL` | `https://127.0.0.1:27124` | |
| `ANKI_CONNECT_URL` | `http://127.0.0.1:8765` | |

`OBSIDIAN_VAULT_PATH` alone is enough because the plugin stores its bearer token
*and* its self-signed certificate in
`<vault>/.obsidian/plugins/obsidian-local-rest-api/data.json`. Reading from there
means no secret is copied into `claude_desktop_config.json`, and a regenerated key
or certificate is picked up on restart instead of needing to be re-pasted.

### TLS

The certificate is pinned as the sole trust anchor for that one connection
(`ssl.SSLContext` + `load_verify_locations(cadata=...)`). This is **stricter**
than the system trust store, not looser — the context rejects every public CA.
Certificate verification and hostname checking both stay on; the cert is
self-signed with `CA:TRUE` and a subjectAltName of IP `127.0.0.1`, so it
validates as its own root.

This avoids both usual options: no `verify=False`, and no machine-wide trust
store modification to repeat per machine and redo whenever the cert is
regenerated.

## Setup

### Prerequisites (both platforms)

1. Obsidian: **Settings → Community plugins →** enable **Local REST API**.
   Enabling it generates the API key; it does not exist beforehand.
2. Anki: **Tools → Add-ons → Get Add-ons →** `2055492159`, then restart Anki.
3. `uv` installed. It does not install or modify any Python.
   **Never run `uv python install --default`** — that puts `python`/`python3` on
   PATH and can shadow an interpreter another project depends on.

Verify the bottom layer before adding MCP on top. If these fail, the problem is
in the app/plugin layer and MCP will only obscure it:

```bash
curl -k https://127.0.0.1:27124/                      # expect status OK
curl -X POST http://localhost:8765 -d '{"action":"version","version":6}'
```

### Wiring it into a client

Don't hand-write the client JSON. These two servers are defined once in
[`../servers.json`](../servers.json) and rendered into every client by
`ai/render.sh` at the repo root:

```sh
$EDITOR ~/.config/dotfiles/mcp.env     # set OBSIDIAN_VAULT_PATH
../../render.sh --list                 # check the detected uv and source paths
../../render.sh --dry-run
../../render.sh
```

`MCP_SRC_DIR` defaults to this directory, so it normally needs no value. The
renderer resolves what used to be hand-edited per machine:

- **The absolute path to `uv`.** Claude Desktop does not reliably inherit the
  user PATH, so a bare `"command": "uv"` often fails with nothing useful
  logged. `${UV_BIN}` is auto-detected — including WinGet's `uv.exe`, which is
  buried under `AppData\Local\Microsoft\WinGet\Packages\astral-sh.uv_*`.
- **Backslash escaping.** A single `\` is a JSON escape character and is the
  most common reason a hand-edited config silently fails to parse. The renderer
  substitutes into parsed JSON and lets `json.dump` re-escape.
- **Windows vs. POSIX form.** Write POSIX paths in `mcp.env`; they are converted
  per client, so one value serves both sides.

Platform notes that are still yours to get right:

- **The vault path.** Current OneDrive puts synced folders under
  `~/Library/CloudStorage/OneDrive-Personal/` on macOS, older setups under
  `~/OneDrive/`.
- **AnkiConnect installs separately on each machine.** Add-ons live in the local
  Anki profile and are not synced by AnkiWeb.
- **The API key and certificate carry over for free**, because both live inside
  the vault and the vault syncs. Nothing to regenerate or re-paste, and cert
  pinning works with no extra step.

Claude Desktop reads its config only at launch. **Quit fully** — from the tray or
menu bar, not just closing the window — then reopen.

## Cross-machine (not implemented)

Everything above binds `127.0.0.1`, which is exactly why a remote machine cannot
reach it: loopback is unreachable from anywhere but the host. WSL2 in default NAT
mode counts as "anywhere else" — reaching these services from WSL needs
`networkingMode=mirrored` in `.wslconfig`, which puts WSL in the host's network
namespace so `localhost` means the same thing on both sides.

For a genuinely remote client, whichever component leaves loopback needs real
authentication and TLS. Prefer an overlay network (Tailscale, WireGuard) and bind
to the overlay interface, rather than binding `0.0.0.0` and publishing to the
LAN — especially for AnkiConnect, which has no authentication at all.

## Troubleshooting — identify which layer is failing

| Symptom | Layer | Likely cause |
|---|---|---|
| `curl` connection-refused | app | Obsidian/Anki not running, or plugin disabled |
| `curl` 401 | app | wrong or stale bearer token |
| `curl` TLS error | transport | certificate not trusted / regenerated since last read |
| Server won't start | server | bad `--directory`, missing runtime, wrong Python |
| Starts, `tools/list` empty | server | failed to reach the underlying API |
| Tool call returns empty result | data | the query genuinely matched nothing |

The last row is the sneaky one. AnkiConnect returns
`{"result": [], "error": null}` for a **nonexistent** deck — a successful, empty,
well-formed response, indistinguishable from a real deck with no cards. Verify
names against `list_decks` before concluding something is empty.

## Development

```bash
uv sync
uv run python -m obsidian_mcp.server   # stdio; expects JSON-RPC on stdin
```

Note that piping messages into a stdio server sends EOF after the last line,
which shuts the server down before slower calls finish. To exercise tool calls by
hand, keep stdin open.
