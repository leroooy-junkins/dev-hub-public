#!/usr/bin/env python3
"""Dev Hub demo seeder: fills a hub with realistic, fictional data.

Three machines (workstation, server, laptop) post AI-usage events and host
snapshots through the normal bearer-token API, exactly as real collectors do.

History is deterministic: each (machine, day) always yields the same sessions,
so re-running never duplicates anything. While the seeder keeps running it also
plays a live session stream on the workstation and refreshes every snapshot, so
the dashboard shows machines online, sessions in progress and fresh commits.

  python3 demo/seed.py            # backfill, then keep the demo live
  python3 demo/seed.py --once     # backfill and exit

Env: HUB_URL (http://127.0.0.1:8000), DEMO_TOKENS (demo/demo-tokens.json),
     DEMO_INTERVAL seconds between ticks (300), DEMO_BACKFILL_DAYS (150).
"""
from __future__ import annotations

import argparse
import datetime as dt
import functools
import hashlib
import json
import math
import os
import pathlib
import random
import sys
import time
import urllib.error
import urllib.request
import uuid

HERE = pathlib.Path(__file__).resolve().parent
HUB = os.environ.get("HUB_URL", "http://127.0.0.1:8000").rstrip("/")
TOKENS_FILE = pathlib.Path(os.environ.get("DEMO_TOKENS", HERE / "demo-tokens.json"))
INTERVAL = int(os.environ.get("DEMO_INTERVAL", "300"))
BACKFILL_DAYS = int(os.environ.get("DEMO_BACKFILL_DAYS", "150"))
HOME = "/home/user"
UTC = dt.timezone.utc
GiB = 1024 ** 3


BASE_DAY = dt.datetime.now(UTC).date()


def D(days_ago: int) -> dt.date:
    return BASE_DAY - dt.timedelta(days=days_ago)


# --------------------------------------------------------------------------- world
# Matches config/projects.json. end=None means still active.
# Dates are anchored relative to BASE_DAY so the 150-day demo window stays fresh.

PROJECTS = {
    "dev-hub": dict(
        path=f"{HOME}/code/dev-hub", start=D(30), end=None, weight=5,
        hosts={"workstation", "laptop"}, remote="https://git.example.com/dev/dev-hub.git",
        unmerged=["feature/demo-seeder"],
        msgs=["Add per-machine usage breakdown", "Stack usage chart by machine", "Collector: report git ahead/behind",
              "Hosts page: show Ollama VRAM split", "Price Antigravity calls by model alias", "Fix day buckets across DST",
              "Overview: 14-day sparkline per assistant", "Retroactive repricing on startup", "Add composite usage indexes",
              "Projects: merge curated updates with git history", "Tolerate unknown snapshot fields", "Quick links with container status",
              "Usage filters push URL state", "Tighten mobile layout", "Collector: age out sent ids", "Show unassigned working directories",
              "Add htmx fragment responses for /usage", "Bump collector to 0.2.4", "Dark mode chart colors", "README: collector setup"]),
    "ledger": dict(
        path=f"{HOME}/code/ledger", start=D(147), end=None, weight=4,
        hosts={"workstation", "laptop"}, remote="https://git.example.com/dev/ledger.git",
        unmerged=["feature/csv-import", "fix/rounding-mode"],
        msgs=["Budget envelopes: rollover at month end", "CSV import: detect date formats", "Add recurring transaction rules",
              "API: paginate /transactions", "Fix cents rounding in split payments", "Reports: category trend chart",
              "Index transactions by account and date", "Payee normalization rules", "Cache account balances",
              "E2E tests for import flow", "Dark mode for reports", "Currency conversion via daily rates", "Tag autocomplete",
              "Fix timezone drift in scheduled jobs", "Bulk recategorize", "Docker compose for local dev", "Net worth snapshot job"]),
    "rag-notes": dict(
        path=f"{HOME}/code/rag-notes", start=D(71), end=None, weight=3,
        hosts={"workstation"}, remote=None, unmerged=[],
        msgs=["Chunk markdown by heading", "Switch embeddings to nomic-embed-text", "Hybrid BM25 + vector search",
              "Watch notes dir and re-index changes", "Cite source notes in answers", "Eval set: 60 questions",
              "Rerank top-20 with local model", "Store vectors in sqlite-vec", "Prompt: answer only from context",
              "CLI: ask with --since filter", "Fix duplicate chunks after rename", "Open WebUI tool integration"]),
    "infra": dict(
        path=f"{HOME}/code/infra", start=D(187), end=None, weight=1,
        hosts={"workstation", "server"}, remote="https://git.example.com/dev/infra.git", unmerged=[],
        msgs=["traefik: add gitea route", "Backups: restic forget policy", "Grafana: node exporter dashboard",
              "Pin image versions", "Add uptime-kuma", "Postgres: nightly dump", "n8n: move to compose profile",
              "Renovate config", "minio: lifecycle rule for old artifacts", "Rotate act_runner token"]),
    "ember": dict(
        path=f"{HOME}/code/ember", start=D(126), end=D(35), weight=2,
        hosts={"workstation", "laptop"}, remote="https://git.example.com/dev/ember.git", unmerged=["wip/lighting"],
        msgs=["Field of view with shadowcasting", "Procedural cave generation", "Inventory and item stacking",
              "Save games with serde", "A* pathing for monsters", "Status effects", "Message log scrollback",
              "Dungeon depth scaling", "Fix off-by-one in map edges", "Ranged attacks and targeting"]),
    "minilang": dict(
        path=f"{HOME}/code/minilang", start=D(184), end=D(76), weight=3,
        hosts={"workstation", "laptop"}, remote="https://git.example.com/dev/minilang.git", unmerged=[],
        msgs=["Pratt parser for expressions", "Type checker: let polymorphism", "Bytecode VM with stack frames",
              "Closures and upvalues", "Constant folding pass", "Error messages with source spans",
              "Garbage collector: mark and sweep", "REPL with history", "Pattern matching on tuples", "Golden tests for codegen"]),
}
SERVER_PATHS = {"infra": "/srv/infra"}  # the server's checkout lives elsewhere
UNASSIGNED = [f"{HOME}/scratch", f"{HOME}/Downloads/dataset-check", "/tmp/repro-pydantic", f"{HOME}/scratch/regex"]

HOSTS = {
    "workstation": dict(rate={0: 4.2, 5: 2.4, 6: 1.8}, tools={"claude": 0.72, "agy": 0.28},
                        hours=[1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 4, 5, 5, 4, 5, 5, 4, 3, 2]),
    "laptop": dict(rate={0: 0.5, 5: 1.2, 6: 1.3}, tools={"claude": 0.5, "agy": 0.5},
                   hours=[2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 2, 3, 4, 4, 3, 3]),
    "server": dict(rate={0: 0.15, 5: 0.3, 6: 0.2}, tools={"claude": 1.0},
                   hours=[0] * 15 + [1] * 9),
}


def rate_for(host: str, day: dt.date) -> float:
    r = HOSTS[host]["rate"]
    return r.get(day.weekday(), r[0])


def weighted(rng: random.Random, items: dict):
    keys = list(items)
    return rng.choices(keys, weights=[items[k] for k in keys])[0]


def poisson(rng: random.Random, lam: float) -> int:
    l, k, p = math.exp(-lam), 0, 1.0
    while True:
        p *= rng.random()
        if p <= l:
            return k
        k += 1


def iso(t: float) -> str:
    return dt.datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%S.") + f"{int(t * 1000) % 1000:03d}Z"


def epoch(day: dt.date, hour: float = 0) -> float:
    return dt.datetime(day.year, day.month, day.day, tzinfo=UTC).timestamp() + hour * 3600


# --------------------------------------------------------------------------- sessions

def project_weights(host: str, day: dt.date) -> dict:
    w = {}
    for slug, p in PROJECTS.items():
        if host not in p["hosts"] or day < p["start"]:
            continue
        if p["end"] and day > p["end"]:
            w[slug] = 0.02  # the odd look back after a project wraps up
        else:
            ramp = min(1.0, ((day - p["start"]).days + 3) / 14)  # new projects ramp up over two weeks
            w[slug] = p["weight"] * ramp
    if host != "server":
        w["~home"] = 0.5
        w["~unassigned"] = 0.35
    return w


def cwd_for(rng: random.Random, host: str, slug: str) -> str:
    if slug == "~home":
        return HOME
    if slug == "~unassigned":
        return rng.choice(UNASSIGNED)
    base = SERVER_PATHS.get(slug, PROJECTS[slug]["path"]) if host == "server" else PROJECTS[slug]["path"]
    return base + rng.choice(["", "", "", "/src", "/tests", "/docs"])


def claude_models(day: dt.date) -> tuple[dict, str]:
    if day >= D(50):
        return {"claude-opus-5-5": 0.65, "claude-sonnet-5-5": 0.35}, "claude-haiku-5-5"
    return {"claude-opus-5": 0.55, "claude-sonnet-5": 0.45}, "claude-haiku-4-5"


def agy_models(day: dt.date) -> dict:
    flash = "gemini-3.8-flash" if day >= D(34) else "gemini-3.7-flash"
    m = {flash: 0.5, "gemini-3.1-pro": 0.25, "claude-sonnet-5-5-high": 0.15, "gemini-pro-default": 0.1}
    if day >= D(15):
        m["gemini-4-argon"] = 0.15
    return m


def lognorm(rng, mu, sigma, lo, hi) -> int:
    return int(max(lo, min(hi, rng.lognormvariate(mu, sigma))))


def make_session(rng: random.Random, host: str, tool: str, slug: str, start: float, day: dt.date,
                 pace: float = 1.0) -> dict:
    """One assistant session: a list of model calls with realistic token shapes."""
    sid = str(uuid.UUID(int=rng.getrandbits(128), version=4))
    cwd = cwd_for(rng, host, slug)
    calls, t = [], start
    if tool == "claude":
        mains, haiku = claude_models(day)
        main = weighted(rng, mains)
        fast = main == "claude-opus-5-5" and rng.random() < 0.08
        one_hour = day >= D(50)
        n, ctx = rng.randint(14, 150), rng.randint(14000, 26000)
        for i in range(n):
            if rng.random() < 0.13:  # background / subagent call on the small model
                calls.append(dict(t=t, model=haiku, input=rng.randint(200, 3000), output=lognorm(rng, 5.0, 0.8, 10, 2000),
                                  cache_read=rng.randint(3000, 22000), w5=rng.randint(0, 4000), w1=0, thinking=0))
            else:
                write = lognorm(rng, 7.3, 0.9, 40, 40000)
                if ctx > 165000:  # auto-compaction
                    ctx, write = rng.randint(20000, 30000), rng.randint(15000, 25000)
                out = lognorm(rng, 6.2, 1.0, 15, 16000)
                inp = rng.randint(1, 12) if rng.random() < 0.85 else rng.randint(200, 3000)
                calls.append(dict(t=t, model=main, speed="fast" if fast else None, input=inp, output=out, cache_read=ctx,
                                  w5=0 if one_hour else write, w1=write if one_hour else 0,
                                  thinking=int(out * rng.uniform(0, 0.5)) if "opus" in main else 0))
                ctx += write
            t += (rng.expovariate(1 / 45) + 6 if rng.random() > 0.05 else rng.uniform(300, 1200)) * pace
    else:
        main = weighted(rng, agy_models(day))
        n, ctx = rng.randint(8, 70), rng.randint(8000, 20000)
        for i in range(n):
            inp = lognorm(rng, 8.4, 0.8, 300, 60000)
            out = lognorm(rng, 6.5, 0.9, 30, 12000)
            calls.append(dict(t=t, model=main, input=inp, output=out, cache_read=ctx, w5=0, w1=0,
                              thinking=int(out * rng.uniform(0.2, 0.7)) if "pro" in main or "argon" in main else 0))
            ctx = min(ctx + inp, 400000)
            t += (rng.expovariate(1 / 60) + 10 if rng.random() > 0.05 else rng.uniform(300, 900)) * pace
    commits = []  # commit times; messages are assigned in order per project (repo_status)
    if slug in PROJECTS and not (PROJECTS[slug]["end"] and day > PROJECTS[slug]["end"]):
        if rng.random() < 0.65:
            commits.append(t + rng.uniform(30, 600))
        if rng.random() < 0.3:
            commits.append(start + (t - start) * rng.uniform(0.3, 0.8))
    return dict(id=sid, host=host, tool=tool, slug=slug, cwd=cwd, start=start, end=t, calls=calls,
                commits=commits, dirty=rng.randint(1, 7), app="agy-ide" if host == "laptop" else "agy-cli")


@functools.lru_cache(maxsize=1024)
def day_sessions(host: str, day: dt.date) -> tuple:
    rng = random.Random(f"{host}|{day.isoformat()}")
    if rng.random() < 0.06:  # a day off
        return ()
    weights = project_weights(host, day)
    if not weights:
        return ()
    out = []
    for _ in range(poisson(rng, rate_for(host, day))):
        tool = weighted(rng, HOSTS[host]["tools"])
        slug = weighted(rng, weights)
        hour = rng.choices(range(24), weights=HOSTS[host]["hours"])[0] + rng.random()
        out.append(make_session(rng, host, tool, slug, epoch(day, hour), day))
    return tuple(out)


_LIVE_CACHE: dict[int, list[dict]] = {}
_LIVE_MAX_KEEP = 512


def live_sessions_until(seed: int, now: float) -> list[dict]:
    """Iteratively generate live sessions started at `seed` up to `now` (bounded memory)."""
    buf = _LIVE_CACHE.setdefault(seed, [])
    while True:
        k = len(buf)
        prev_end = seed - 35 * 60 if k == 0 else buf[-1]["end"]
        rng = random.Random(f"live|{seed}|{k}")
        start = prev_end + (0 if k == 0 else rng.uniform(8, 35) * 60)
        if start > now:
            break
        day = dt.datetime.fromtimestamp(start, UTC).date()
        w = {s: v for s, v in project_weights("workstation", day).items() if s in PROJECTS and v >= 1}
        if not w:
            w = {"dev-hub": 1.0}
        buf.append(make_session(rng, "workstation", "claude" if rng.random() < 0.75 else "agy",
                                weighted(rng, w), start, day, pace=2.2))
    if len(buf) > _LIVE_MAX_KEEP:
        del buf[:-_LIVE_MAX_KEEP]
    return buf


def all_sessions(now: float, live_seed: int | None) -> list[dict]:
    today = dt.datetime.fromtimestamp(now, UTC).date()
    first = max(today - dt.timedelta(days=BACKFILL_DAYS), min(p["start"] for p in PROJECTS.values()))
    out = []
    d = first
    while d <= today:
        for h in HOSTS:
            out.extend(s for s in day_sessions(h, d) if s["start"] <= now)
        d += dt.timedelta(days=1)
    if live_seed is not None:
        out.extend(live_sessions_until(live_seed, now))
    return out


def events_of(s: dict, now: float) -> list[dict]:
    evs = []
    for i, c in enumerate(s["calls"]):
        if c["t"] > now:
            break
        e = {"session": s["id"], "ts": iso(c["t"]), "model": c["model"], "project": s["cwd"],
             "input": c["input"], "output": c["output"], "cache_read": c["cache_read"], "thinking": c["thinking"]}
        if s["tool"] == "claude":
            e |= {"id": "msg_" + hashlib.sha1(f"{s['id']}{i}".encode()).hexdigest()[:24], "app": "claude-code",
                  "cache_write_5m": c["w5"], "cache_write_1h": c["w1"], "speed": c.get("speed")}
        else:
            e |= {"id": f"{s['id']}:{i}", "app": s["app"]}
        evs.append(e)
    return evs


# --------------------------------------------------------------------------- snapshots

def wave(now: float, period: float, phase: float = 0) -> float:
    return 0.5 + 0.5 * math.sin(2 * math.pi * (now / period + phase))


def up_for(seconds: float) -> str:
    if seconds < 3600:
        return f"Up {max(1, int(seconds // 60))} minutes"
    if seconds < 2 * 86400:
        h = int(seconds // 3600)
        return "Up About an hour" if h == 1 else f"Up {h} hours"
    return f"Up {int(seconds // 86400)} days"


def busy(sessions: list[dict], host: str, now: float, window: float = 600) -> list[dict]:
    return [s for s in sessions if s["host"] == host and s["start"] <= now <= s["end"] + window]


def repo_status(slug: str, host: str, sessions: list[dict], now: float) -> dict:
    p = PROJECTS[slug]
    path = SERVER_PATHS.get(slug, p["path"]) if host == "server" else p["path"]
    msgs = p["msgs"]
    times = sorted(t for s in sessions if s["slug"] == slug for t in s["commits"] if t <= now)
    commits = [(t, msgs[i % len(msgs)]) for i, t in enumerate(times)][::-1]
    mine = [s for s in sessions if s["slug"] == slug and s["host"] == host]
    last_here = max((s["end"] for s in mine), default=0)
    behind = 0
    if host != "workstation":  # other checkouts are only as fresh as their last session
        seen = [c for c in commits if c[0] <= last_here + 900]
        behind, commits = len(commits) - len(seen), seen
    ahead = sum(1 for s in mine for t in s["commits"] if now - 5400 < t <= now) if p["remote"] else None
    active = [s for s in mine if s["start"] <= now <= s["end"] + 3600]
    first_ts = epoch(p["start"], 15.3)
    branch = "feature/csv-import" if (slug, host) == ("ledger", "laptop") else "main"
    unmerged = [b for b in p["unmerged"] if b != branch]
    st = {"slug": slug, "path": path, "remote": p["remote"],
          "branch": branch,
          "dirty": active[-1]["dirty"] if active else 0,
          "first_commit_ts": iso(first_ts),
          "recent": [{"ts": iso(t), "msg": m} for t, m in commits[:8]],
          "branches": ["main"] + p["unmerged"], "unmerged": unmerged}
    if commits:
        st["last_commit_ts"], st["last_commit_msg"] = iso(commits[0][0]), commits[0][1]
    if p["remote"]:
        st["ahead"], st["behind"] = ahead or 0, behind
    return st


OLLAMA_WS = [("qwen2.5-coder:14b", 9.0), ("qwen2.5-coder:1.5b", 0.99), ("llama3.1:8b", 4.9), ("mistral-small:24b", 14.3),
             ("deepseek-r1:14b", 9.0), ("nomic-embed-text:latest", 0.27), ("llava:13b", 8.0)]


def ollama_ws(now: float, sessions: list[dict]) -> dict:
    rng = random.Random(f"ollama|{int(now // 1800)}")
    gb = dict(OLLAMA_WS)

    def m(name, ctx, vram=1.0):
        size = int(gb[name] * GiB * (1.12 if ctx > 8192 else 1.0))
        return {"name": name, "size": size, "size_vram": int(size * vram), "context_length": ctx,
                "expires_at": iso(now + rng.uniform(60, 290))}
    loaded = [m("qwen2.5-coder:1.5b", 4096)]
    if any(s["slug"] == "rag-notes" for s in busy(sessions, "workstation", now, 1800)) or rng.random() < 0.3:
        loaded += [m("nomic-embed-text:latest", 8192), m("llama3.1:8b", 16384)]
    elif rng.random() < 0.35:
        loaded.append(m("mistral-small:24b", 32768, vram=0.81))
    elif rng.random() < 0.5:
        loaded.append(m("qwen2.5-coder:14b", 32768))
    return {"ok": True, "loaded": loaded,
            "installed": [{"name": n, "size": int(g * GiB)} for n, g in OLLAMA_WS]}


SERVER_CONTAINERS = [
    ("dev-hub", "dev-hub:latest", 6, ""), ("traefik", "traefik:v3.1", 21, ""),
    ("gitea", "gitea/gitea:1.22", 21, " (healthy)"), ("gitea-runner", "gitea/act_runner:0.2.11", 21, ""),
    ("postgres", "postgres:16-alpine", 21, " (healthy)"), ("redis", "redis:7-alpine", 21, ""),
    ("grafana", "grafana/grafana:11.2.0", 9, ""), ("prometheus", "prom/prometheus:v2.54.1", 9, ""),
    ("node-exporter", "prom/node-exporter:v1.8.2", 21, ""), ("minio", "minio/minio:RELEASE.2024-10-02T17-50-41Z", 21, " (healthy)"),
    ("uptime-kuma", "louislam/uptime-kuma:1", 21, " (healthy)"), ("n8n", "n8nio/n8n:1.62.1", 2, " (unhealthy)"),
]


def snapshot(host: str, now: float, sessions: list[dict]) -> dict:
    rng = random.Random(f"snap|{host}|{int(now // 60)}")
    act = min(2, len(busy(sessions, host, now)))
    snap = {"host": host, "collector_version": "0.2.4", "ts": iso(now), "errors": [], "services": [], "containers": []}
    if host == "workstation":
        uptime = 3 * 86400 + now % (6 * 86400)
        snap["system"] = dict(load1=round(0.6 + 1.8 * act + 2.5 * wave(now, 1700) + rng.random(), 2), cpus=16,
                              mem_total=64 * GiB, mem_avail=int((38 - 6 * act - 8 * wave(now, 5400)) * GiB),
                              uptime=uptime, temp_c=round(44 + 9 * act + 6 * wave(now, 1700) + rng.random() * 2, 1),
                              disks=[{"mount": "/", "total": 931 * GiB, "used": int((531 + 4 * wave(now, 86400 * 7)) * GiB)},
                                     {"mount": "/data", "total": 3726 * GiB, "used": 1712 * GiB}])
        snap["ollama"] = ollama_ws(now, sessions)
        snap["services"] = [{"name": "Open WebUI", "ok": True, "detail": "HTTP 200"},
                            {"name": "Ollama", "ok": True, "detail": "HTTP 200"}]
        snap["containers"] = [
            {"name": "open-webui", "image": "ghcr.io/open-webui/open-webui:main", "state": "running",
             "status": up_for(uptime - 40) + " (healthy)"},
            {"name": "ledger-db", "image": "postgres:16-alpine", "state": "running", "status": up_for(uptime - 300)},
            {"name": "ledger-redis", "image": "redis:7-alpine", "state": "running", "status": up_for(uptime - 300)},
        ]
    elif host == "server":
        uptime = 21 * 86400 + now % (30 * 86400)
        snap["system"] = dict(load1=round(0.4 + 0.6 * wave(now, 3600, 0.3) + rng.random() * 0.3, 2), cpus=8,
                              mem_total=32 * GiB, mem_avail=int((13.5 - 2 * wave(now, 7200)) * GiB),
                              uptime=uptime, temp_c=round(41 + 4 * wave(now, 3600) + rng.random(), 1),
                              disks=[{"mount": "/", "total": 476 * GiB, "used": 196 * GiB},
                                     {"mount": "/srv", "total": 7452 * GiB, "used": int((6240 + 30 * wave(now, 86400 * 9)) * GiB)},
                                     {"mount": "/backup", "total": 3726 * GiB, "used": 2349 * GiB}])
        snap["services"] = [{"name": "Gitea", "ok": True, "detail": "HTTP 200"},
                            {"name": "Postgres", "ok": True, "detail": "open"},
                            {"name": "Nightly backup", "ok": True, "detail": "active"},
                            {"name": "Uptime Kuma", "ok": True, "detail": "HTTP 200"}]
        snap["containers"] = [{"name": n, "image": img, "state": "running",
                               "status": up_for(min(uptime - 120, days * 86400 + now % 86400)) + h}
                              for n, img, days, h in SERVER_CONTAINERS]
    else:
        uptime = now % 86400 / 2 + 3600
        snap["system"] = dict(load1=round(0.5 + 1.2 * act + rng.random() * 0.5, 2), cpus=8, mem_total=32 * GiB,
                              mem_avail=int((19 - 4 * act) * GiB), uptime=uptime, temp_c=round(52 + 8 * act + rng.random() * 3, 1),
                              disks=[{"mount": "/", "total": 476 * GiB, "used": 341 * GiB}])
        snap["ollama"] = {"ok": True, "loaded": [], "installed": [{"name": "llama3.2:3b", "size": int(2.0 * GiB)},
                                                                   {"name": "qwen2.5-coder:1.5b", "size": int(0.99 * GiB)}]}
    snap["repos"] = [repo_status(slug, host, sessions, now) for slug, p in PROJECTS.items() if host in p["hosts"]]
    return snap


def laptop_awake(now: float, sessions: list[dict]) -> bool:
    return bool(busy(sessions, "laptop", now, 1200))


# --------------------------------------------------------------------------- main

def post(token: str, path: str, body) -> None:
    req = urllib.request.Request(HUB + path, data=json.dumps(body).encode(), method="POST",
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        r.read()


def wait_for_hub() -> None:
    for _ in range(120):
        try:
            with urllib.request.urlopen(HUB + "/healthz", timeout=3):
                return
        except OSError:
            time.sleep(2)
    sys.exit(f"hub not reachable at {HUB}")


def tick(tokens: dict, now: float, live_seed: int | None, sent: set, first: bool) -> None:
    sessions = all_sessions(now, live_seed)
    cutoff = now - 2 * 86400
    recent_ids: set[str] = set()
    batches: dict = {}
    for s in sessions:
        if not first and s["end"] < cutoff:
            continue
        for e in events_of(s, now):
            if s["end"] >= cutoff:
                recent_ids.add(e["id"])
            if e["id"] not in sent:
                batches.setdefault((s["host"], s["tool"]), []).append(e)
    total = 0
    for (host, tool), evs in sorted(batches.items()):
        for i in range(0, len(evs), 2000):
            post(tokens[host], "/api/v1/usage", {"host": host, "tool": tool, "events": evs[i:i + 2000]})
        sent.update(e["id"] for e in evs)
        total += len(evs)
    # Keep `sent` bounded to recent/active sessions once backfill has succeeded.
    sent.intersection_update(recent_ids)
    for host in HOSTS:
        if host == "laptop" and not first and not laptop_awake(now, sessions):
            continue  # asleep: the hub shows it as last seen a while ago
        post(tokens[host], "/api/v1/snapshot", snapshot(host, now, sessions))
    print(f"{iso(now)}  {len(sessions)} sessions, {total} new events", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--once", action="store_true", help="backfill once and exit")
    args = ap.parse_args()
    tokens = {host: tok for tok, host in json.loads(TOKENS_FILE.read_text()).items()}
    missing = set(HOSTS) - set(tokens)
    if missing:
        sys.exit(f"{TOKENS_FILE} has no token for: {', '.join(sorted(missing))}")
    wait_for_hub()
    seed = int(time.time())
    live = None if args.once else seed
    sent: set = set()
    first = True
    while True:
        try:
            tick(tokens, time.time(), live, sent, first)
            first = False
        except (OSError, urllib.error.HTTPError) as e:
            print(f"tick failed: {e}", file=sys.stderr, flush=True)
        if args.once:
            return 0
        time.sleep(INTERVAL)


if __name__ == "__main__":
    sys.exit(main())
