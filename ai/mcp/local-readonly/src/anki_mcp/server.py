"""Read-only MCP server for a local Anki collection, via the AnkiConnect add-on.

AnkiConnect exposes every operation it supports - including addNote, deleteDecks
and updateNoteFields - through a single POST endpoint, distinguished only by an
"action" string. There is no URL or verb to restrict, so read-only has to be
enforced on that string instead.

_ALLOWED_ACTIONS below is the entirety of that enforcement. _call rejects anything
outside it before a request is even constructed, which makes write actions
unreachable rather than merely unused.

AnkiConnect also ships with no authentication. That is tolerable only because it
binds 127.0.0.1 by default, so nothing off this machine can reach it; the missing
auth and the loopback binding are a pair, and changing one without the other is
the mistake to avoid.
"""

from __future__ import annotations

import os
from typing import Any

import httpx
from fastmcp import FastMCP

DEFAULT_URL = "http://127.0.0.1:8765"

#: Read-only allowlist. Adding a name here is the only way to widen what this
#: server can do, which makes the security boundary one line long and reviewable.
_ALLOWED_ACTIONS = frozenset(
    {
        "version",
        "deckNames",
        "findNotes",
        "findCards",
        "notesInfo",
    }
)

mcp = FastMCP("anki-readonly")


def _call(action: str, **params: Any) -> Any:
    """Send one AnkiConnect action, refusing anything not on the allowlist."""
    if action not in _ALLOWED_ACTIONS:
        raise PermissionError(
            f"action {action!r} is not in this server's read-only allowlist"
        )

    payload: dict[str, Any] = {"action": action, "version": 6}
    if params:
        payload["params"] = params

    r = httpx.post(
        os.environ.get("ANKI_CONNECT_URL", DEFAULT_URL), json=payload, timeout=30.0
    )
    r.raise_for_status()
    body = r.json()

    # AnkiConnect answers HTTP 200 even when the call failed, so the "error" field
    # is the real status. Checking the status code alone reads failures as success.
    if body.get("error"):
        raise RuntimeError(f"AnkiConnect: {body['error']}")
    return body.get("result")


@mcp.tool
def list_decks() -> list[str]:
    """List every deck name in the collection.

    "::" separates parent from child, so "Math::Statistics" is a subdeck of
    "Math". The hierarchy lives in the string; the response is a flat list.
    """
    return sorted(_call("deckNames"))


@mcp.tool
def search_cards(query: str, limit: int = 25) -> dict[str, Any]:
    """Search the collection with Anki's search syntax and return note fields.

    Examples: 'deck:Statistics', 'tag:leech', '"bayes rule"',
    'deck:Math::Statistics is:due', 'added:7'.

    Caution: a wrong deck or tag name returns a successful empty result, exactly
    like a correct name with nothing in it. AnkiConnect cannot distinguish them,
    so check names against list_decks before concluding something is empty.

    Field values are stored as HTML and are returned unmodified.

    Args:
        query: An Anki search expression.
        limit: Maximum notes to return in full. total_matched always reports the
            true match count, so truncation is visible rather than silent.
    """
    ids = _call("findNotes", query=query)
    if not ids:
        return {"total_matched": 0, "returned": 0, "notes": []}

    notes = _call("notesInfo", notes=ids[:limit])
    return {
        "total_matched": len(ids),
        "returned": len(notes),
        "notes": [
            {
                "noteId": n.get("noteId"),
                "modelName": n.get("modelName"),
                "tags": n.get("tags", []),
                "fields": {
                    name: field.get("value", "")
                    for name, field in (n.get("fields") or {}).items()
                },
            }
            for n in notes
        ],
    }


@mcp.tool
def deck_stats(deck: str) -> dict[str, Any]:
    """Card counts for one deck: total, due, new, and suspended.

    Counts cards rather than notes, since one note can generate several cards and
    the scheduling states below are per-card. Includes subdecks, matching Anki's
    own behaviour.

    A deck that returns all zeros may simply not exist - see the caution on
    search_cards.

    Args:
        deck: Exact deck name from list_decks, e.g. "Math::Statistics".
    """
    scope = f'deck:"{deck}"'
    return {
        "deck": deck,
        "total": len(_call("findCards", query=scope)),
        "due": len(_call("findCards", query=f"{scope} is:due")),
        "new": len(_call("findCards", query=f"{scope} is:new")),
        "suspended": len(_call("findCards", query=f"{scope} is:suspended")),
    }


def main() -> None:
    """Serve over stdio, which is how Claude Desktop launches local servers."""
    mcp.run()


if __name__ == "__main__":
    main()
