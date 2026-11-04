# Dev Hub

AI-assisted work spreads fast: a session on one project, another on a different machine, a third in a different assistant, and the context that ties it together lives only in your head. **Dev Hub** is a self-hosted dashboard, written in **Haskell**, that keeps that context in one place: for each project, what it is, where it stands, what changed last, which machines and models worked on it, and what the AI work cost. Coming back to a project takes a glance instead of an excavation.

---

## Why

- **Resume without re-reading history.** Every project shows when it started, when it was last touched, its latest update, and a short summary.
- **Nothing drifts off untracked.** Sessions are attributed to projects automatically by working directory; any directory that matches no project is listed so you can claim it.
- **Half-finished work stays visible.** Git state sits next to AI activity: uncommitted changes, unpushed commits, open branches, repos with no remote.
- **See who did what.** Usage breaks down by machine, model, assistant, project, and session, with spend estimated at API list prices.
- **Short sessions, long memory.** Keep each AI session small and scoped; the running record lives in the hub, not in any single chat.

---

## Features

- **Project Registry & Git Tracking**: One card per project with summary, links, a major-updates timeline, started/updated dates, recent commits, and per-repo branch and dirty state. Session activity is mapped to projects via longest-path matching.
- **AI Usage Tracking & API Pricing Equivalent**: Tracks token metrics (prompt, completion, cache reads, cache writes, thinking tokens) from Claude Code and Antigravity, estimating costs at published API list prices.
- **Host Health & Local LLM Monitoring**: Lightweight host snapshots including load averages, RAM/disk usage, CPU temperatures, running Docker containers, and loaded Ollama models (VRAM usage, context size).
- **Lightweight Architecture**: No Node.js toolchain or heavy client-side UI libraries. Server-rendered HTML via Lucid, targeted dynamic updates via htmx.

---

## Architecture

```
 each machine                                   hub host
 ────────────                                   ────────
 Claude Code / Antigravity logs                 Haskell hub (Warp + Servant)
   + host, Docker, Ollama, git state              ├─ ingest: auth → price → attribute
        │                                         ├─ pages:  Lucid HTML + htmx
 dev_hub_collect.py (systemd user timer) ──POST──▶│
        stdlib Python, every 5 min    bearer token └─ SQLite (WAL)
```

- **Haskell hub (`hub/`)**: GHC 9.6+ / Cabal. Servant defines the API at the type level and runs on Warp; Lucid renders type-safe HTML on the server; htmx handles partial page swaps. No frontend build step.
- **Storage**: SQLite in WAL mode behind a single `MVar Connection`. Writes arrive as periodic batches, so serializing access avoids lock contention and keeps memory under ~20 MB.
- **Attribution**: `Registry.hs` maps each session's working directory to the project with the longest matching path.
- **Pricing**: `Pricing.hs` resolves model IDs by longest prefix against `config/pricing.json`. Raw token counts are stored, so changing prices reprices history on restart.
- **Ingest**: Idempotent. Usage events are keyed by `(host, tool, id)`; snapshots are upserted per host. Browser routes are read-only; only authenticated collectors write.

| Module | Role |
|---|---|
| `hub/app/Main.hs` | Entry point: config, DB init, startup repricing, handlers, Warp listeners |
| `hub/src/Api.hs` | Type-level Servant API definition |
| `hub/src/Db.hs` | Schema, transactions, aggregation queries |
| `hub/src/Pages.hs` | Overview, Usage, Projects, Hosts, Pricing pages |
| `hub/src/Registry.hs` | Project registry and path attribution |
| `hub/src/Pricing.hs` | Model price resolution and cost multipliers |
| `hub/src/Types.hs` | Domain types and permissive JSON decoders |

Full detail, including extension guides, is in [ARCHITECTURE.md](ARCHITECTURE.md).

---

## Quickstart

### Try the demo

```bash
docker compose -f docker-compose.demo.yml up -d --build
```

Open [http://localhost:8000](http://localhost:8000). A seeder (`demo/seed.py`) posts through the normal collector API as three fictional machines (`workstation`, `server`, `laptop`): about five months of Claude Code and Antigravity sessions across six projects, host snapshots with Docker containers and Ollama models, and git state for each repo. It keeps running, so sessions progress, commits land and machines stay online; the laptop drops offline when idle and one container reports unhealthy, so the alerts have something to show.

Without Docker, start the hub with `HUB_TOKENS=../demo/demo-tokens.json HUB_HOSTS=workstation,server,laptop cabal run dev-hub` from `hub/`, then run `python3 demo/seed.py` (add `--once` to backfill and exit).

### Option 1: Docker Compose (Recommended)

1. **Configure Token Authentication**:
   Create a `config/tokens.json` file mapping bearer tokens to host identifiers, then set `HUB_HOSTS` in `docker-compose.yml` to the same host names:
   ```bash
   cp config/tokens.json.example config/tokens.json
   ```

2. **Start the Hub**:
   ```bash
   docker compose up -d
   ```

3. **Verify**:
   Open [http://localhost:8000](http://localhost:8000) in your browser.

---

### Option 2: Native Build with Cabal

#### Prerequisites
- GHC 9.6+ (GHC 9.10 recommended)
- Cabal 3.10+
- SQLite3 development headers (`libsqlite3-dev`), zlib (`zlib1g-dev`), and GMP (`libgmp-dev`)

#### Build & Run
```bash
cd hub
cabal update
cabal build
cabal run dev-hub
```

By default, the server binds to `127.0.0.1:8000` using SQLite database `hub.db`.

---

## Configuration

Dev Hub reads its configuration from the directory specified by `HUB_CONFIG` (defaults to `../config` or `./config`):

### 1. `config/projects.json`
Defines active projects and paths used to attribute AI assistant sessions and git repositories, plus the Overview quick links. The shipped file matches the demo; replace it with your own:
```json
{
  "home": "/home/user",
  "quick_links": [
    {"label": "Open WebUI", "url": "http://localhost:3000", "host": "workstation", "container": "open-webui"}
  ],
  "projects": [
    {
      "slug": "rag-notes",
      "name": "Notes RAG",
      "description": "Ask questions of a markdown notes folder.",
      "paths": ["/home/user/code/rag-notes"],
      "models": ["llama3.1:8b"],
      "links": [{"label": "Open WebUI", "url": "http://localhost:3000"}],
      "summary": "A paragraph about the whole project.",
      "updates": [{"date": "2026-10-15", "text": "Hybrid search and reranking."}],
      "color": 3
    }
  ]
}
```
A quick link with `host` and `container` shows a status dot from that container's last reported state.

### 2. `config/pricing.json`
Specifies model pricing per 1M tokens. Models are matched against usage logs using the longest model-ID prefix match.
```json
{
  "models": [
    {
      "match": "claude-sonnet-4",
      "label": "Claude Sonnet 4.x",
      "input": 3.0,
      "output": 15.0,
      "cache_read": 0.3
    }
  ]
}
```

### 3. `tokens.json`
Maps bearer tokens to machine hostnames. Required for authenticating collector posts:
```json
{
  "replace-with-a-long-random-token": "workstation"
}
```

### Environment Variables

| Variable | Default | Description |
|---|---|---|
| `HUB_PORT` | `8000` | HTTP listen port |
| `HUB_BIND` | `127.0.0.1` | Comma-separated list of bind IP addresses |
| `HUB_DB` | `hub.db` | Path to the SQLite database file |
| `HUB_CONFIG` | `../config` | Path to the configuration directory |
| `HUB_TOKENS` | `$HUB_CONFIG/tokens.json` | Path to the tokens JSON file |
| `HUB_STATIC` | `static` | Path to static assets (`app.css`, `app.js`, etc.) |
| `HUB_HOSTS` | `workstation` | Comma-separated order of hosts displayed on `/hosts` |

---

## Setting Up the Collector

Each host machine runs a lightweight Python 3 collector script (`collector/dev_hub_collect.py`) using only standard libraries.

### 1. Configure the Collector
On the client host, create `~/.config/dev-hub/collector.json`:
```json
{
  "hub": "http://127.0.0.1:8000",
  "token": "replace-with-a-long-random-token",
  "host": "workstation",
  "mounts": ["/"],
  "docker": true,
  "services": [
    {"name": "Open WebUI", "url": "http://127.0.0.1:3000/health"}
  ]
}
```

### 2. Install as a Systemd User Timer
```bash
bash collector/install.sh
systemctl --user enable --now dev-hub-collect.timer
```

This runs `dev_hub_collect.py` every 5 minutes, collecting transcript token deltas and posting system health snapshots to the Hub.

---

## API Endpoints

| Endpoint | Method | Auth | Description |
|---|---|---|---|
| `/` | `GET` | None | Web UI: Overview dashboard |
| `/usage` | `GET` | None | Web UI: AI usage metrics & time-series breakdowns |
| `/projects` | `GET` | None | Web UI: Project directory and git commit history |
| `/hosts` | `GET` | None | Web UI: Host hardware metrics and container status |
| `/pricing` | `GET` | None | Web UI: Configured token pricing table |
| `/healthz` | `GET` | None | Simple health check returning `"ok"` |
| `/api/v1/usage` | `POST` | Bearer | Ingests a batch of AI usage events |
| `/api/v1/snapshot` | `POST` | Bearer | Ingests a host hardware/service snapshot |
| `/api/v1/registry` | `GET` | Bearer | Returns the raw `projects.json` for collectors |

---

## Guide for AI Coding Assistants

When extending or customizing Dev Hub:
- **Routing**: Handled in `hub/src/Api.hs` using Servant types.
- **Rendering**: Pages are written in `hub/src/Pages.hs` using Lucid DSL. Interactive elements utilize `htmx` attributes (`hx-get`, `hx-post`, `hx-target`).
- **Database Operations**: Queries and schema definitions reside in `hub/src/Db.hs`. Connection safety is ensured by an `MVar Connection`.
- **Collector Plugins**: Add collectors under `collector/` (e.g. `collector/my_tool.py`) following the patterns in `collector/claude.py` and `collector/agy.py`.
