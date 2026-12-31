"""Read-only MCP server for an Obsidian vault, via the Local REST API plugin.

Read-only here is structural, not a setting. This module defines no function that
writes. The only HTTP verbs it can emit are GET, plus the single POST that
/search/simple/ requires in order to carry its query in a request body. There is
no flag to misconfigure and no write code path to reach, so read-only survives
both a bad config and a careless future edit.
"""

from __future__ import annotations

import json
import os
import ssl
from pathlib import Path
from typing import Any

import httpx
from fastmcp import FastMCP

DEFAULT_BASE_URL = "https://127.0.0.1:27124"
PLUGIN_DATA = Path(".obsidian/plugins/obsidian-local-rest-api/data.json")

mcp = FastMCP("obsidian-readonly")

_client: httpx.Client | None = None


def _plugin_config() -> tuple[str, str | None]:
    """Read the bearer token and TLS certificate from the plugin's own settings.

    The plugin already stores both in data.json inside the vault, which makes that
    file the single source of truth. Two consequences worth the coupling: no secret
    has to be copied into claude_desktop_config.json, and a regenerated key or
    certificate is picked up on the next restart instead of needing to be
    re-pasted. OBSIDIAN_API_KEY still overrides, for setups where the vault path
    is not available.
    """
    key = os.environ.get("OBSIDIAN_API_KEY")
    cert: str | None = None

    vault = os.environ.get("OBSIDIAN_VAULT_PATH")
    if vault:
        path = Path(vault) / PLUGIN_DATA
        if not path.is_file():
            raise RuntimeError(
                f"No plugin settings at {path}. Is OBSIDIAN_VAULT_PATH the vault "
                "root, and is the Local REST API plugin enabled?"
            )
        data = json.loads(path.read_text(encoding="utf-8"))
        key = key or data.get("apiKey")
        cert = (data.get("crypto") or {}).get("cert")

    if not key:
        raise RuntimeError(
            "No API key. Set OBSIDIAN_VAULT_PATH to the vault root (preferred, also "
            "supplies the certificate) or OBSIDIAN_API_KEY directly."
        )
    return key, cert


def _ssl_context(cert_pem: str | None) -> ssl.SSLContext | bool:
    """Trust exactly the plugin's certificate and nothing else.

    This is stricter than the system trust store, not looser: a context built this
    way rejects every public CA, so the only server it will talk to is the one
    holding this specific key. The plugin's certificate is self-signed with
    CA:TRUE and a subjectAltName of IP 127.0.0.1, so it validates as its own root
    and hostname checking stays on.

    Pinning here rather than installing the certificate machine-wide keeps the
    system trust store untouched and makes the setup portable.
    """
    if not cert_pem:
        # No certificate available, so fall back to the system CAs. Against the
        # plugin's self-signed certificate this fails loudly, which is the point:
        # better a clear TLS error than a silently unverified connection.
        return True
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.check_hostname = True
    ctx.load_verify_locations(cadata=cert_pem)
    return ctx


def _get_client() -> httpx.Client:
    """Build the HTTP client on first use.

    Deferred rather than done at import time so that a misconfiguration surfaces
    as a tool-call error the caller can read, instead of killing the process
    during startup where the message would land only in Claude Desktop's log.
    """
    global _client
    if _client is None:
        key, cert = _plugin_config()
        _client = httpx.Client(
            base_url=os.environ.get("OBSIDIAN_BASE_URL", DEFAULT_BASE_URL),
            headers={"Authorization": f"Bearer {key}"},
            verify=_ssl_context(cert),
            timeout=30.0,
        )
    return _client


@mcp.tool
def list_notes(folder: str = "") -> list[str]:
    """List the notes and subfolders directly inside one vault folder.

    Pass "" for the vault root. Entries ending in "/" are subfolders; everything
    else is a file. This is not recursive - call again with a subfolder to descend.

    Args:
        folder: Vault-relative folder path, e.g. "Statistics". "" means the root.
    """
    path = folder.strip("/")
    r = _get_client().get(f"/vault/{path}/" if path else "/vault/")
    if r.status_code == 404:
        raise FileNotFoundError(f"No folder {folder!r} in the vault")
    r.raise_for_status()
    return r.json().get("files", [])


@mcp.tool
def get_note(path: str) -> str:
    """Return the raw Markdown of one note, including its YAML frontmatter.

    Args:
        path: Vault-relative path including the .md extension, e.g.
            "Statistics/Bayes rule.md". Use list_notes or search_notes to
            discover exact paths.
    """
    r = _get_client().get(
        f"/vault/{path.lstrip('/')}", headers={"Accept": "text/markdown"}
    )
    if r.status_code == 404:
        raise FileNotFoundError(f"No note at {path!r}")
    r.raise_for_status()
    return r.text


@mcp.tool
def search_notes(query: str, context_length: int = 120) -> list[dict[str, Any]]:
    """Search note text across the whole vault and return matches with context.

    This is literal keyword matching, not semantic search: "bayesian" will not
    find "Bayes". Returns each hit's path, a relevance score, and surrounding
    text. An empty list means nothing matched.

    Args:
        query: Literal text to look for.
        context_length: Characters of surrounding text to include per match.
    """
    # POST, but a read: the endpoint takes its query in the request body rather
    # than the URL. HTTP method and read/write semantics are separate things.
    r = _get_client().post(
        "/search/simple/",
        params={"query": query, "contextLength": context_length},
    )
    r.raise_for_status()
    return r.json()


def main() -> None:
    """Serve over stdio, which is how Claude Desktop launches local servers."""
    mcp.run()


if __name__ == "__main__":
    main()
