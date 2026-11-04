# Dev Hub

**Dev Hub** is a self-hosted dashboard, written in **Haskell**, for tracking AI coding-assistant usage, project status and machine health across several machines. A small Python collector on each machine reports Claude Code and Antigravity token usage, git state, host metrics, Docker containers and Ollama models to the hub. The hub attributes usage to projects by working directory, estimates cost at API list prices, and serves the results as server-rendered pages.

Screenshots below are from the bundled demo (fictional machines and projects).

| Overview | Usage |
|---|---|
| ![Overview page: alerts, quick links, machines, AI usage and projects](docs/screenshots/overview.png) | ![Usage page: filters, totals, cost-per-day chart by machine, and breakdown table](docs/screenshots/usage.png) |
| **Projects** | **Hosts** |
| ![Projects page: project card with summary, major updates, recent commits, AI usage and git state](docs/screenshots/projects.png) | ![Hosts page: system metrics, disks, Ollama models, services and containers](docs/screenshots/hosts.png) |

**Mobile.** The pages are responsive and work in mobile browsers (viewport meta tag, layout reflow at 640px and below). Same demo at 390 px wide:

| Overview | Usage | Projects | Hosts |
|---|---|---|---|
| <img src="docs/screenshots/mobile-overview.png" alt="Overview page on a phone"> | <img src="docs/screenshots/mobile-usage.png" alt="Usage page on a phone"> | <img src="docs/screenshots/mobile-projects.png" alt="Projects page on a phone"> | <img src="docs/screenshots/mobile-hosts.png" alt="Hosts page on a phone"> |

---

## Features

- **Project Registry & Git Tracking**: One card per project with summary, links, a major-updates timeline, started/updated dates, recent commits, and per-repo git state (branch, changed files, unpushed commits, missing upstream, local-only repos, open branches). AI sessions are mapped to projects by longest working-directory prefix; working directories that match no project are listed under "Unassigned" so they can be added to the registry.
- **AI Usage Tracking & API Pricing Equivalent**: Tracks input, output, cache-read, cache-write (5m/1h) and thinking tokens from Claude Code and Antigravity, priced at published API list rates (including long-context tiers and Claude fast mode). Usage can be filtered and grouped by machine, assistant, model, project, working directory, session, day or hour.
- **Host Health & Local LLM Monitoring**: Per-host snapshots with 1-minute load average, RAM and disk usage, uptime, CPU temperature, HTTP service checks, Docker containers (all, with state and health), and Ollama models (loaded models with VRAM share and context length, plus the installed list).
- **Alerts**: The Overview flags hosts with missing or stale collector reports, disks at 90%+ usage, failing services, stopped or unhealthy containers, collector errors, and models with no configured price.
- **Lightweight Architecture**: No Node.js toolchain or client-side UI framework. Pages are server-rendered with Lucid; htmx swaps results in place when the Usage page filters change.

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
- **Storage**: SQLite in WAL mode behind a single `MVar Connection`. Writes arrive as small periodic batches from collectors, so serializing access is sufficient and avoids lock contention.
- **Attribution**: `Registry.hs` maps each session's working directory to the project with the longest matching path. A working directory equal to `home` is attributed to "Home directory"; anything else unmatched goes to "Unassigned".
- **Pricing**: `Pricing.hs` resolves model IDs by longest prefix against `config/pricing.json`. Raw token counts are stored, and on startup every event is repriced and re-attributed, so edits to `pricing.json` or `projects.json` apply to history after a restart.
- **Ingest**: Idempotent. Usage events are keyed by `(host, tool, id)`; snapshots are upserted per host. Browser routes are read-only; only authenticated collectors write, and each token may only post for its own host.

| Module | Role |
|---|---|
| `hub/app/Main.hs` | Entry point: config, DB init, startup repricing, handlers, Warp listeners |
| `hub/src/Api.hs` | Type-level Servant API definition |
| `hub/src/Config.hs` | Environment variables and tokens file loading |
| `hub/src/Db.hs` | Schema, transactions, aggregation queries |
| `hub/src/Html.hs` | Servant `HTML` content type for Lucid |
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
   Create `config/tokens.json` mapping bearer tokens to host names, then set `HUB_HOSTS` in `docker-compose.yml` to the same host names:
   ```bash
   cp config/tokens.json.example config/tokens.json
   ```

2. **Start the Hub**:
   ```bash
   docker compose up -d
   ```
   `./config` is mounted read-only at `/app/config` and the database lives in the `dev-hub-data` volume. Set `TZ` (e.g. in `.env`) so day buckets and "Today" use your local time zone; it defaults to UTC.

3. **Verify**:
   Open [http://localhost:8000](http://localhost:8000) in your browser.

---

### Option 2: Native Build with Cabal

#### Prerequisites
- GHC 9.6+ (GHC 9.10 recommended; the Docker image uses 9.10)
- Cabal 3.10+
- SQLite3 development headers (`libsqlite3-dev`), zlib (`zlib1g-dev`), and GMP (`libgmp-dev`)

#### Build & Run
```bash
cd hub
cabal update
cabal build
cabal run dev-hub
```

Run from `hub/`: the defaults resolve config from `../config`, static assets from `./static`, and the SQLite database at `./hub.db`. The server binds to `127.0.0.1:8000`. If `config/tokens.json` is missing the hub still starts, but rejects all collector posts.

---

## Configuration

Dev Hub reads `projects.json` and `pricing.json` from the directory given by `HUB_CONFIG` (default `../config`). Both are loaded at startup; restart the hub after editing them.

### 1. `config/projects.json`
Defines projects and the paths used to attribute AI sessions and choose which git repos collectors report on, plus the Overview quick links. The shipped file matches the demo; replace it with your own:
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
      "started": "2026-06-01",
      "updates": [{"date": "2026-10-15", "text": "Hybrid search and reranking."}],
      "color": 3
    }
  ]
}
```
- Only `slug` and `name` are required per project; the rest are optional.
- `home` defaults to `/home/user`. Sessions run directly in it are shown as "Home directory".
- `started` overrides the start date when work began before the git or AI history shows.
- `color` picks an accent from 1–8 (0 = neutral); omit it to assign by position.
- A quick link with `host` and `container` shows a status dot from that container's last reported state.

### 2. `config/pricing.json`
Model prices in USD per 1M tokens. A model ID is matched by the longest configured `match` prefix.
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
- `match`, `input` and `output` are required.
- `cache_read` defaults to 0.1× input; `cache_write_5m` and `cache_write_1h` default to 1.25× and 2× input.
- `long_context: {"above": <prompt tokens>, "input": ..., "output": ...}` applies a second rate set above a prompt-size threshold.
- `fast_multiplier` scales the cost of Claude fast-mode requests; `label` and `note` are display-only.

### 3. `config/tokens.json`
Maps bearer tokens to host names. Required for collector posts; a token may only post data for its own host. The path can be overridden with `HUB_TOKENS`.
```json
{
  "replace-with-a-long-random-token": "workstation"
}
```

### Environment Variables

| Variable | Default | Description |
|---|---|---|
| `HUB_PORT` | `8000` | HTTP listen port |
| `HUB_BIND` | `127.0.0.1` | Comma-separated bind addresses; each binds independently and retries every 5 s if it fails (e.g. a VPN address not yet up at boot) |
| `HUB_DB` | `hub.db` | Path to the SQLite database file |
| `HUB_CONFIG` | `../config` | Directory containing `projects.json` and `pricing.json` |
| `HUB_TOKENS` | `$HUB_CONFIG/tokens.json` | Path to the tokens JSON file |
| `HUB_STATIC` | `static` | Path to static assets (`app.css`, `app.js`, `htmx.min.js`, `favicon.svg`) |
| `HUB_HOSTS` | `workstation` | Comma-separated hosts, in the order shown on the dashboard |
| `TZ` | system zone | Time zone for day buckets and "Today" |

---

## Setting Up the Collector

Each machine runs `collector/dev_hub_collect.py`, a Python 3 script that uses only the standard library. Each run it:
- reads new Claude Code transcript lines (tracked by file offset) and Antigravity conversation databases, and posts only events that are new or changed;
- fetches the project registry from the hub and reports git state for each project path present on the machine;
- posts a host snapshot: system metrics, configured service checks, Docker containers and Ollama models.

### 1. Configure the Collector
On each machine, create `~/.config/dev-hub/collector.json`:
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
- `host` must match the host name the token maps to in `tokens.json`.
- `mounts` lists the filesystems to report disk usage for (default `["/"]`).
- `docker` defaults to `false`; when `true`, containers are read with `docker ps -a`.
- `services` are HTTP health checks.
- `ollama` (optional) sets the Ollama API URL; default `http://127.0.0.1:11434`.

### 2. Install as a Systemd User Timer
```bash
bash collector/install.sh
systemctl --user enable --now dev-hub-collect.timer
```

`install.sh` copies the collector to `~/.local/share/dev-hub/collector/` and writes a user service and timer that run it every 5 minutes (`Persistent=true`, so missed runs catch up after sleep or reboot).

---

## API Endpoints

| Endpoint | Method | Auth | Description |
|---|---|---|---|
| `/` | `GET` | None | Overview: alerts, quick links, machines, AI usage, projects |
| `/usage` | `GET` | None | AI usage tables and time series; query params `tool`, `host`, `window`, `group`, `project`, `model`, `metric` |
| `/projects` | `GET` | None | Project cards, git state and unassigned working directories |
| `/hosts` | `GET` | None | Host metrics, services, containers and Ollama models |
| `/pricing` | `GET` | None | Configured pricing table and unpriced models |
| `/static/*` | `GET` | None | Static assets |
| `/healthz` | `GET` | None | Health check; returns plain-text `ok` |
| `/api/v1/usage` | `POST` | Bearer | Ingests a batch of AI usage events |
| `/api/v1/snapshot` | `POST` | Bearer | Ingests a host snapshot (system, services, containers, Ollama, git repos) |
| `/api/v1/registry` | `GET` | Bearer | Returns the raw `projects.json` for collectors |

---

## Guide for AI Coding Assistants

When extending or customizing Dev Hub:
- **Routing**: Defined in `hub/src/Api.hs` as Servant types; handlers are in `hub/app/Main.hs`.
- **Rendering**: Pages are written in `hub/src/Pages.hs` using the Lucid DSL. Browser routes are read-only GETs; the Usage filter form uses `hx-get`, `hx-target` and `hx-push-url`.
- **Database Operations**: Queries and schema definitions reside in `hub/src/Db.hs`. All access goes through a single `MVar Connection` (`withConn`).
- **New AI Assistants**: Add a parser module under `collector/` following `collector/claude.py` and `collector/agy.py`, call it from `main()` in `collector/dev_hub_collect.py`, and add its tool ID to the assistant lists in `hub/src/Pages.hs` (`toolName`, the Usage filter, and the Overview and Projects tables). See "How to Extend" in [ARCHITECTURE.md](ARCHITECTURE.md).
