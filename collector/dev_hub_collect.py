#!/usr/bin/env python3
"""Dev Hub collector: pushes AI-usage events and a host snapshot to the hub.

Stdlib only. Run from a systemd user timer every few minutes.
Config: ~/.config/dev-hub/collector.json
  {"hub": "http://127.0.0.1:8000", "token": "...", "host": "workstation",
   "mounts": ["/"], "docker": false,
   "services": [{"name": "Open WebUI", "url": "http://127.0.0.1:3000/health"}]}
State: ~/.local/state/dev-hub/collector.json (delete it to resend everything).
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import pathlib
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import agy  # noqa: E402
import claude  # noqa: E402

VERSION = "0.2.4"
HOME = pathlib.Path.home()
CONFIG = HOME / ".config" / "dev-hub" / "collector.json"
STATE = HOME / ".local" / "state" / "dev-hub" / "collector.json"
CHUNK = 2000
MAX_AGE = 7 * 86400  # age out sent ids after 7 days


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def http(cfg: dict, method: str, path: str, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(cfg["hub"].rstrip("/") + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + cfg["token"])
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b"null")


def get_json(url: str, timeout=3):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.loads(r.read())


def run(*cmd, timeout=10) -> str:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=True).stdout.strip()


# ---------------------------------------------------------------- usage

def digest(ev: dict) -> str:
    return hashlib.sha1(json.dumps(ev, sort_keys=True).encode()).hexdigest()[:12]


def push_usage(cfg: dict, state: dict, tool: str, events: list[dict]) -> int:
    """Send events that are new or changed since the last run. state["sent"][tool]
    maps event id -> [digest, last seen]; ids unseen for MAX_AGE are dropped."""
    now = int(time.time())
    sent = state.setdefault("sent", {}).setdefault(tool, {})
    fresh = [(e, d) for e in events if (d := digest(e)) != (sent.get(e["id"]) or [None])[0]]
    for i in range(0, len(fresh), CHUNK):
        part = fresh[i:i + CHUNK]
        http(cfg, "POST", "/api/v1/usage", {"host": cfg["host"], "tool": tool, "events": [e for e, _ in part]})
        for e, d in part:
            sent[e["id"]] = [d, now]
    for e in events:
        if e["id"] in sent:
            sent[e["id"]][1] = now
    state["sent"][tool] = {k: v for k, v in sent.items() if v[1] >= now - MAX_AGE}
    return len(fresh)


# ---------------------------------------------------------------- snapshot

def system_info(cfg: dict) -> dict:
    load1 = float(open("/proc/loadavg").read().split()[0])
    mem = {}
    for line in open("/proc/meminfo"):
        k, v = line.split(":", 1)
        mem[k] = int(v.split()[0]) * 1024
    disks = []
    for m in cfg.get("mounts", ["/"]):
        try:
            s = os.statvfs(m)
        except OSError:
            continue
        used = (s.f_blocks - s.f_bfree) * s.f_frsize
        # total excludes root-reserved blocks, like df, so % used and free match what non-root writers see
        disks.append({"mount": m, "total": used + s.f_bavail * s.f_frsize, "used": used})
    return {
        "load1": load1, "cpus": os.cpu_count() or 1,
        "mem_total": mem.get("MemTotal", 0), "mem_avail": mem.get("MemAvailable", 0),
        "uptime": float(open("/proc/uptime").read().split()[0]),
        "temp_c": cpu_temp(), "disks": disks,
    }


def cpu_temp() -> float | None:
    for zone in sorted(pathlib.Path("/sys/class/thermal").glob("thermal_zone*")):
        try:
            if (zone / "type").read_text().strip() in ("x86_pkg_temp", "TCPU", "cpu-thermal", "cpu_thermal"):
                return int((zone / "temp").read_text()) / 1000
        except OSError:
            continue
    for hw in pathlib.Path("/sys/class/hwmon").glob("hwmon*"):
        try:
            if (hw / "name").read_text().strip() in ("coretemp", "k10temp", "cpu_thermal"):
                return int((hw / "temp1_input").read_text()) / 1000
        except OSError:
            continue
    return None


def ollama_info(cfg: dict) -> dict:
    base = cfg.get("ollama", "http://127.0.0.1:11434")
    try:
        ps = get_json(base + "/api/ps").get("models", [])
        tags = get_json(base + "/api/tags").get("models", [])
    except (OSError, ValueError):
        return {"ok": False}
    return {
        "ok": True,
        "loaded": [{"name": m["name"], "size": m.get("size", 0), "size_vram": m.get("size_vram", 0),
                    "context_length": m.get("context_length"), "expires_at": m.get("expires_at")} for m in ps],
        "installed": [{"name": m["name"], "size": m.get("size", 0)} for m in tags],
    }


def service_status(svc: dict) -> dict:
    out = {"name": svc["name"], "ok": False, "detail": ""}
    try:
        if "systemd" in svc:
            cmd = ["systemctl"] + (["--user"] if svc.get("user") else []) + ["is-active", svc["systemd"]]
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
            state = r.stdout.strip()
            out.update(ok=state == "active", detail=state)
        elif "url" in svc:
            try:
                with urllib.request.urlopen(svc["url"], timeout=4) as r:
                    out.update(ok=r.status < 400, detail=f"HTTP {r.status}")
            except urllib.error.HTTPError as e:
                out.update(ok=e.code < 500 and svc.get("accept_4xx", False), detail=f"HTTP {e.code}")
        elif "tcp" in svc:
            host, port = svc["tcp"].rsplit(":", 1)
            with socket.create_connection((host, int(port)), timeout=3):
                out.update(ok=True, detail="open")
    except Exception as e:  # noqa: BLE001 - surface any probe failure as down
        out["detail"] = type(e).__name__ + (f": {e}" if str(e) else "")
    return out


def containers() -> list[dict]:
    lines = run("docker", "ps", "-a", "--format", "{{json .}}").splitlines()
    out = []
    for line in lines:
        c = json.loads(line)
        out.append({"name": c.get("Names", ""), "image": c.get("Image", ""),
                    "state": c.get("State", ""), "status": c.get("Status", "")})
    return out


def repo_status(slug: str, path: str) -> dict | None:
    p = pathlib.Path(path)
    if not (p / ".git").exists():
        return None

    def git(*a):
        return run("git", "-C", path, *a)

    try:
        branch = git("rev-parse", "--abbrev-ref", "HEAD")
    except subprocess.CalledProcessError:  # no commits yet
        branch = git("symbolic-ref", "--short", "HEAD")
    st = {"slug": slug, "path": path, "branch": branch}
    st["dirty"] = len([x for x in git("status", "--porcelain").splitlines() if x])
    try:
        st["remote"] = git("remote", "get-url", "origin")
    except subprocess.CalledProcessError:
        st["remote"] = None
    try:
        behind, ahead = git("rev-list", "--left-right", "--count", "@{u}...HEAD").split()
        st["ahead"], st["behind"] = int(ahead), int(behind)
    except subprocess.CalledProcessError:
        pass  # no upstream
    try:
        ts, _, msg = git("log", "-1", "--format=%aI%x00%s").partition("\x00")
        st["last_commit_ts"], st["last_commit_msg"] = ts, msg
    except subprocess.CalledProcessError:
        pass  # empty repo
    try:
        roots = git("log", "--max-parents=0", "--format=%aI", "HEAD").split()
        st["first_commit_ts"] = min(roots, key=lambda t: dt.datetime.fromisoformat(t)) if roots else None
        recent = git("log", "--no-merges", "-n", "8", "--format=%aI%x00%s").splitlines()
        st["recent"] = [{"ts": t, "msg": m} for t, _, m in (r.partition("\x00") for r in recent)]
    except subprocess.CalledProcessError:
        pass  # empty repo
    st["branches"] = git("for-each-ref", "refs/heads", "--format=%(refname:short)").splitlines()
    try:
        st["unmerged"] = git("branch", "--no-merged", "HEAD", "--format=%(refname:short)").splitlines()
    except subprocess.CalledProcessError:
        st["unmerged"] = []
    return st


def snapshot(cfg: dict) -> dict:
    errors: list[str] = []
    snap: dict = {"host": cfg["host"], "collector_version": VERSION,
                  "ts": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")}

    def section(name, fn):
        try:
            return fn()
        except Exception as e:  # noqa: BLE001
            errors.append(f"{name}: {type(e).__name__}: {e}")
            return None

    snap["system"] = section("system", lambda: system_info(cfg))
    snap["ollama"] = section("ollama", lambda: ollama_info(cfg))
    snap["services"] = [service_status(s) for s in cfg.get("services", [])]
    if cfg.get("docker"):
        snap["containers"] = section("docker", containers) or []
    reg = section("registry", lambda: http(cfg, "GET", "/api/v1/registry")) or {}
    repos = []
    for proj in reg.get("projects", []):
        for path in proj.get("paths", []):
            r = section(f"git {path}", lambda: repo_status(proj["slug"], path))
            if r:
                repos.append(r)
    snap["repos"] = repos
    snap["errors"] = errors
    return snap


# ---------------------------------------------------------------- main

def main() -> int:
    if not CONFIG.exists():
        log(f"config missing: {CONFIG} does not exist. Create it or see README.md for instructions.")
        return 1
    cfg = json.loads(CONFIG.read_text())
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    rc = 0
    try:
        cevs, offsets = claude.collect(HOME, state.get("claude_offsets", {}))
        n = push_usage(cfg, state, "claude", cevs)
        state["claude_offsets"] = offsets
        log(f"claude: {n} new/updated of {len(cevs)} read")
    except Exception as e:  # noqa: BLE001 - one failing source must not block the rest
        log(f"claude: {e}")
        rc = 1
    try:
        aevs, agy_cache, parsed = agy.collect(HOME, state.get("agy_dbs"))
        n = push_usage(cfg, state, "agy", aevs)
        state["agy_dbs"] = agy_cache  # only once pushed, like claude_offsets
        log(f"agy: {n} new/updated of {len(aevs)} read ({parsed}/{len(agy_cache['dbs'])} dbs parsed)")
    except Exception as e:  # noqa: BLE001 - one failing source must not block the rest
        log(f"agy: {e}")
        rc = 1
    STATE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.replace(STATE)
    try:
        http(cfg, "POST", "/api/v1/snapshot", snapshot(cfg))
        log("snapshot: sent")
    except Exception as e:  # noqa: BLE001 - one failing source must not block the rest
        log(f"snapshot: {e}")
        rc = 1
    return rc


if __name__ == "__main__":
    sys.exit(main())
