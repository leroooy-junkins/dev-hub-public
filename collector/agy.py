"""Antigravity ("agy") usage collector.

Reads per-model-call token usage from Antigravity's local conversation stores:

  ~/.gemini/antigravity-cli/conversations/<cascade-uuid>.db   -> app "agy-cli"
  ~/.gemini/antigravity/conversations/<cascade-uuid>.db       -> app "agy-ide"

Both apps use the same SQLite schema. Every value of interest is a protobuf blob,
decoded here with a minimal wire-format reader. Field numbers were identified
empirically (no .proto available):

gen_metadata.data (one row per model call; `idx` is the call index):
  1   request/response info
      1.17.2  usage:  1=model enum  2=uncached prompt tokens  3=output tokens (thinking+visible)
                      5=cached prompt tokens  6=provider enum (24 Google, 26 Anthropic/Vertex, 31 OpenAI)
                      9=thinking tokens  10=visible output tokens  11=response id
      1.17.3  error text (failed call; usage then has only the model enum)
      1.19    model id as served, e.g. "gemini-3.8-flash"
  2   packed varint list of step indices produced by this call
steps.metadata (per step):
  1 created, 6/7 generation start/end, 8 completed (Timestamp{1:sec, 2:nanos})
  9 the same usage message as gen_metadata 1.17.2 (on the model-response step)
trajectory_metadata_blob.data:
  1.1 workspace URI ("file:///home/user/...")   2 trajectory created (Timestamp)

The databases are opened read-only without creating sidecar files (see _query);
nothing under ~/.gemini is ever written.
"""
from __future__ import annotations

import datetime as _dt
import json
import pathlib
import shutil
import sqlite3
import sys
import tempfile
import urllib.parse

APPS = (("antigravity-cli", "agy-cli"), ("antigravity", "agy-ide"))
# Bump when extraction changes, so every cached conversation DB is parsed again.
PARSER_VERSION = 1


# --- protobuf wire format -----------------------------------------------------

def _varint(b: bytes, i: int) -> tuple[int, int]:
    r = s = 0
    while True:
        c = b[i]
        i += 1
        r |= (c & 0x7F) << s
        s += 7
        if c < 0x80:
            return r, i


def _fields(b: bytes) -> dict[int, list]:
    """Decode one message level into {field: [values]} (ints or raw bytes)."""
    out: dict[int, list] = {}
    i, n = 0, len(b)
    while i < n:
        key, i = _varint(b, i)
        f, wt = key >> 3, key & 7
        if wt == 0:
            v, i = _varint(b, i)
        elif wt == 1:
            v, i = b[i:i + 8], i + 8
        elif wt == 5:
            v, i = b[i:i + 4], i + 4
        elif wt == 2:
            ln, i = _varint(b, i)
            v, i = b[i:i + ln], i + ln
        else:
            raise ValueError(f"unsupported wire type {wt}")
        if i > n:
            raise ValueError("truncated message")
        out.setdefault(f, []).append(v)
    return out


def _msg(d: dict, *path: int) -> dict:
    for f in path:
        v = d.get(f)
        if not v or not isinstance(v[0], (bytes, bytearray)):
            return {}
        d = _fields(v[0])
    return d


def _int(d: dict, f: int) -> int:
    v = d.get(f)
    return v[0] if v and isinstance(v[0], int) else 0


def _str(d: dict, f: int) -> str | None:
    v = d.get(f)
    if not v or not isinstance(v[0], (bytes, bytearray)):
        return None
    try:
        return v[0].decode()
    except UnicodeDecodeError:
        return None


def _packed(b: bytes) -> list[int]:
    out, i = [], 0
    while i < len(b):
        v, i = _varint(b, i)
        out.append(v)
    return out


# Malformed protobuf / out-of-range timestamps: skip the record, not the run.
_BAD = (ValueError, IndexError, OverflowError, OSError)


def _ts(d: dict) -> str | None:
    """Timestamp message {1: seconds, 2: nanos} -> ISO-8601 UTC with ms and Z."""
    sec = _int(d, 1)
    if sec <= 0:
        return None
    t = _dt.datetime.fromtimestamp(sec, _dt.timezone.utc) + _dt.timedelta(microseconds=_int(d, 2) // 1000)
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def _uri_path(uri: str | None) -> str | None:
    if uri and uri.startswith("file://"):
        return urllib.parse.unquote(urllib.parse.urlparse(uri).path) or None
    return None


# --- sqlite access --------------------------------------------------------------

def _query(db: pathlib.Path, queries: list[str]) -> list[list[tuple]]:
    """Run queries without leaving any trace next to the DB.

    The DBs are WAL-mode. A plain mode=ro open of an idle DB (no -wal/-shm present)
    makes SQLite *create* empty -wal/-shm sidecars it then can't remove, so:
      no sidecars   -> immutable=1 (nothing to miss, no files created)
      both present  -> mode=ro (agy is/was live; join the normal reader protocol)
      otherwise, or on any error -> query a temp copy of db/-wal/-shm.
    """
    def run(path: pathlib.Path, immutable: bool) -> list[list[tuple]]:
        uri = f"file:{urllib.parse.quote(str(path))}?mode=ro" + ("&immutable=1" if immutable else "")
        con = sqlite3.connect(uri, uri=True)
        try:
            return [con.execute(q).fetchall() for q in queries]
        finally:
            con.close()

    wal, shm = (db.with_name(db.name + s).exists() for s in ("-wal", "-shm"))
    if wal == shm:
        try:
            return run(db, immutable=not wal)
        except sqlite3.DatabaseError as e:
            if "no such table" in str(e):
                raise
    with tempfile.TemporaryDirectory(prefix="agy-collect-") as tmp:
        dst = pathlib.Path(tmp) / db.name
        for suffix in ("", "-wal", "-shm"):
            src = db.with_name(db.name + suffix)
            if src.exists():
                shutil.copy2(src, dst.with_name(dst.name + suffix))
        return run(dst, immutable=False)


def _summary_workspaces(app_dir: pathlib.Path) -> dict[str, str]:
    db = app_dir / "conversation_summaries.db"
    if not db.exists():
        return {}
    try:
        (rows,) = _query(db, ["select conversation_id, workspace_uris from conversation_summaries"])
    except sqlite3.DatabaseError:
        return {}
    out = {}
    for cid, uris in rows:
        try:
            first = (json.loads(uris) or [None])[0]
        except (ValueError, TypeError):
            continue
        p = _uri_path(first)
        if p:
            out[cid] = p
    return out


# --- per-conversation extraction -------------------------------------------------

def _conversation(db: pathlib.Path, app: str, ws_fallback: dict[str, str]) -> list[dict] | None:
    """Usage events of one conversation DB, or None if it could not be read."""
    session = db.stem
    try:
        meta_rows, steps, gens = _query(db, [
            "select data from trajectory_metadata_blob",
            "select idx, metadata from steps where metadata is not null",
            "select idx, data from gen_metadata order by idx",
        ])
    except sqlite3.DatabaseError as e:
        print(f"agy: skipping {db}: {e}", file=sys.stderr)
        return None

    project, created = None, None
    for (blob,) in meta_rows:
        if blob:
            try:
                m = _fields(blob)
                project = _uri_path(_str(_msg(m, 1), 1))
                created = _ts(_msg(m, 2))
            except (ValueError, IndexError):
                pass
    project = project or ws_fallback.get(session)

    by_resp: dict[str, str] = {}
    by_step: dict[int, str] = {}
    for idx, blob in steps:
        try:
            m = _fields(blob)
            ts = _ts(_msg(m, 7)) or _ts(_msg(m, 8)) or _ts(_msg(m, 1))
            if not ts:
                continue
            rid = _str(_msg(m, 9), 11)
        except _BAD:
            continue
        by_step[idx] = ts
        if rid:
            by_resp[rid] = ts

    events = []
    for gidx, blob in gens:
        try:
            top = _fields(blob)
            req = _msg(top, 1)
            u = _msg(req, 17, 2)
        except _BAD:
            continue
        if not any(k in u for k in (2, 3, 5, 10)):
            continue  # failed call (429/503/network) - no tokens billed/recorded
        thinking = _int(u, 9)
        output = _int(u, 3) or thinking + _int(u, 10)
        ts = by_resp.get(_str(u, 11) or "")
        if not ts and top.get(2) and isinstance(top[2][0], (bytes, bytearray)):
            try:
                ts = next((by_step[s] for s in _packed(top[2][0]) if s in by_step), None)
            except _BAD:
                ts = None
        events.append({
            "id": f"{session}:{gidx}",
            "session": session,
            "ts": ts or created or "1970-01-01T00:00:00.000Z",
            "model": _str(req, 19) or "unknown",
            "project": project,
            "input": _int(u, 2),
            "output": output,
            "cache_read": _int(u, 5),
            "cache_write_5m": 0,
            "cache_write_1h": 0,
            "thinking": thinking,
            "app": app,
        })
    return events


def _sig(db: pathlib.Path, workspace: str | None) -> list:
    """Changes whenever the DB, its WAL sidecars, or its workspace fallback change."""
    out: list = []
    for suffix in ("", "-wal", "-shm"):
        try:
            st = db.with_name(db.name + suffix).stat()
            out += [st.st_mtime_ns, st.st_size]
        except FileNotFoundError:
            out += [0, 0]
    return out + [workspace]


def collect(home: pathlib.Path, cache: dict | None = None) -> tuple[list[dict], dict, int]:
    """Usage events under home/.gemini from conversation DBs that changed since `cache`.

    Returns (events, new_cache, dbs_parsed). Pass new_cache back next run, and only after
    the events were delivered, so a failed push re-reads them. Idempotent: same input ->
    same ids. With no cache every DB is parsed.
    """
    old = cache.get("dbs", {}) if cache and cache.get("v") == PARSER_VERSION else {}
    sigs: dict[str, list] = {}
    events: dict[str, dict] = {}
    parsed = 0
    for dirname, app in APPS:
        app_dir = pathlib.Path(home) / ".gemini" / dirname
        conv = app_dir / "conversations"
        if not conv.is_dir():
            continue
        ws = _summary_workspaces(app_dir)
        for db in sorted(conv.glob("*.db")):
            sig = _sig(db, ws.get(db.stem))
            if old.get(str(db)) == sig:
                sigs[str(db)] = sig
                continue
            evs = _conversation(db, app, ws)
            parsed += 1
            if evs is None:
                continue  # unreadable now; no cache entry, so it is retried next run
            sigs[str(db)] = sig
            for ev in evs:
                events.setdefault(ev["id"], ev)
    return sorted(events.values(), key=lambda e: (e["ts"], e["id"])), {"v": PARSER_VERSION, "dbs": sigs}, parsed


if __name__ == "__main__":
    import collections
    import socket

    evs, _, _ = collect(pathlib.Path.home())
    print(f"host={socket.gethostname()} events={len(evs)} "
          f"sessions={len({e['session'] for e in evs})}")
    if evs:
        print(f"range: {evs[0]['ts']} .. {evs[-1]['ts']}")
    keys = ("input", "output", "cache_read", "thinking")
    agg: dict[tuple, collections.Counter] = collections.defaultdict(collections.Counter)
    for e in evs:
        c = agg[(e["app"], e["model"])]
        c["calls"] += 1
        for k in keys:
            c[k] += e[k]
    print(f"{'app':8} {'model':28} {'calls':>6} {'input':>12} {'output':>11} {'cache_read':>13} {'thinking':>10}")
    for (app, model), c in sorted(agg.items()):
        print(f"{app:8} {model:28} {c['calls']:>6} {c['input']:>12,} {c['output']:>11,} "
              f"{c['cache_read']:>13,} {c['thinking']:>10,}")
    tot = collections.Counter()
    for c in agg.values():
        tot.update(c)
    print(f"{'TOTAL':37} {tot['calls']:>6} {tot['input']:>12,} {tot['output']:>11,} "
          f"{tot['cache_read']:>13,} {tot['thinking']:>10,}")
