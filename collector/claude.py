"""Claude Code usage from ~/.claude/projects/**/*.jsonl transcripts.

Each API response is written as one or more `assistant` lines sharing
message.id; later lines carry the final usage, so the last one wins.
Reads incrementally: `offsets` maps file path -> [inode, bytes consumed].
"""
from __future__ import annotations

import json
import os
import pathlib


def _event(d: dict) -> dict | None:
    m = d.get("message") or {}
    u = m.get("usage")
    model = m.get("model")
    if not u or not model or model == "<synthetic>":
        return None
    cc = u.get("cache_creation") or {}
    w5 = cc.get("ephemeral_5m_input_tokens")
    w1 = cc.get("ephemeral_1h_input_tokens")
    if w5 is None and w1 is None:  # older transcripts: no TTL split
        w5, w1 = u.get("cache_creation_input_tokens") or 0, 0
    return {
        "id": m.get("id") or d.get("requestId") or d.get("uuid"),
        "session": d.get("sessionId") or d.get("session_id") or "unknown",
        "ts": d.get("timestamp"),
        "model": model,
        "project": d.get("cwd"),
        "app": "claude-code",
        "speed": u.get("speed"),
        "input": u.get("input_tokens") or 0,
        "output": u.get("output_tokens") or 0,
        "cache_read": u.get("cache_read_input_tokens") or 0,
        "cache_write_5m": w5 or 0,
        "cache_write_1h": w1 or 0,
        "thinking": (u.get("output_tokens_details") or {}).get("thinking_tokens") or 0,
    }


def collect(home: pathlib.Path, offsets: dict) -> tuple[list[dict], dict]:
    """Return (new or updated events, new offsets). Offsets are only advanced
    past complete lines, so a transcript mid-write is picked up next run."""
    root = pathlib.Path(home) / ".claude" / "projects"
    events: dict[str, dict] = {}
    new_offsets: dict = {}
    for path in sorted(root.glob("**/*.jsonl")):
        try:
            st = path.stat()
        except OSError:
            continue
        key = str(path)
        ino, off = offsets.get(key, [st.st_ino, 0])
        if ino != st.st_ino or off > st.st_size:
            off = 0
        if off == st.st_size:
            new_offsets[key] = [st.st_ino, off]
            continue
        try:
            with open(path, "rb") as f:
                f.seek(off)
                chunk = f.read()
        except OSError:  # removed or unreadable since stat(): skip, retry next run
            continue
        end = chunk.rfind(b"\n") + 1  # only whole lines
        for line in chunk[:end].splitlines():
            if b'"assistant"' not in line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("type") != "assistant":
                continue
            ev = _event(d)
            if ev and ev["id"] and ev["ts"]:
                events[ev["id"]] = ev
        new_offsets[key] = [st.st_ino, off + end]
    return sorted(events.values(), key=lambda e: e["ts"]), new_offsets


if __name__ == "__main__":
    evs, _ = collect(pathlib.Path.home(), {})
    print(len(evs), "events", os.uname().nodename)
