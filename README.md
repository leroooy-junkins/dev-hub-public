# Dev Hub

**Dev Hub** is a self-hosted dashboard, written in **Haskell**, for tracking AI coding-assistant usage, project status and machine health across several machines. A small Python collector on each machine reports Claude Code and Antigravity token usage, git state, host metrics, Docker containers and Ollama models. The hub attributes usage to projects by working directory, estimates cost at API list prices, and serves server-rendered pages.

Screenshots are from the bundled demo (fictional machines and projects).

| Overview | Usage |
|---|---|
| ![Overview page: alerts, quick links, machines, AI usage and projects](docs/screenshots/overview.png) | ![Usage page: filters, totals, cost-per-day chart by machine, and breakdown table](docs/screenshots/usage.png) |
| **Projects** | **Hosts** |
| ![Projects page: project card with summary, Built with list, major updates, recent commits, AI usage and git state](docs/screenshots/projects.png) | ![Hosts page: system metrics, disks, Ollama models, services and containers](docs/screenshots/hosts.png) |

The pages also work in mobile browsers. Here is the same demo at 390 px wide:

| Overview | Usage | Projects | Hosts |
|---|---|---|---|
| <img src="docs/screenshots/mobile-overview.png" alt="Overview page on a phone"> | <img src="docs/screenshots/mobile-usage.png" alt="Usage page on a phone"> | <img src="docs/screenshots/mobile-projects.png" alt="Projects page on a phone"> | <img src="docs/screenshots/mobile-hosts.png" alt="Hosts page on a phone"> |

## Features

- **Projects**: one card per project with a plain-language summary, a collapsible "Built with" list, major updates, recent commits, and per-repo git state (changed files, unpushed commits, missing upstream, open branches). AI sessions are matched to projects by working directory. Directories that match no project are listed so you can add them.
- **AI usage**: input, output, cache and thinking tokens from Claude Code and Antigravity, priced at API list rates, including long-context tiers and Claude fast mode. You can filter and group by machine, assistant, model, project, directory, session, day or hour.
- **Hosts**: load, memory, disks, uptime and CPU temperature, plus HTTP service checks, Docker containers and Ollama models (loaded and installed).
- **Alerts**: missing or stale collector reports, disks at 90% or more, failing services, unhealthy containers, collector errors and unpriced models.
- **Light stack**: the pages are rendered on the server with Lucid, and htmx updates the Usage results in place. There is no Node.js toolchain and no client-side framework.

[ARCHITECTURE.md](ARCHITECTURE.md) covers the design, data flow, API and extension guides.

## Quickstart

### Try the demo

```bash
docker compose -f docker-compose.demo.yml up -d --build
```

Open <http://localhost:8000>. A seeder (`demo/seed.py`) posts through the normal collector API as three fictional machines (`workstation`, `server`, `laptop`). It backfills about five months of sessions across six projects, plus host snapshots and git state, and then keeps the data live. The laptop goes offline when idle and one container reports unhealthy, so the alerts have something to show. If you open the demo by a host name other than an IP address or `localhost`, set `HUB_ALLOWED_HOSTS` in `.env`.

To run it without Docker, start the hub from `hub/` with `HUB_TOKENS=../demo/demo-tokens.json HUB_HOSTS=workstation,server,laptop cabal run dev-hub`. Then run `python3 demo/seed.py` (add `--once` to backfill and exit).

### Docker Compose

```bash
cp config/tokens.json.example config/tokens.json   # map tokens to host names
docker compose up -d --build
```

Set `HUB_HOSTS` in `docker-compose.yml` to the same host names. `./config` is mounted read-only and the database lives in the `dev-hub-data` volume. Set `TZ` (e.g. in `.env`) so day buckets and "Today" use your time zone; the default is UTC.

### Native build

You need GHC 9.6+ (the Docker image uses 9.10), Cabal 3.10+, and the SQLite, zlib and GMP development headers (`libsqlite3-dev zlib1g-dev libgmp-dev`).

```bash
cd hub
cabal update && cabal build
cabal run dev-hub
```

Run it from `hub/`. The defaults read config from `../config` and static files from `./static`, keep the database at `./hub.db`, and listen on `127.0.0.1:8000`. Without `config/tokens.json` the hub still starts, but it rejects all collector posts.

## Configuration

The hub reads `projects.json` and `pricing.json` from `HUB_CONFIG` at startup; restart after editing them. Edits apply to all history, because every event is repriced and re-attributed on startup. `dev-hub --check-config` validates both files and exits (with Docker: `docker compose run --rm dev-hub --check-config`).

### `config/projects.json`

Projects, the paths used to attribute AI sessions and pick the git repos to report, and the Overview quick links. The shipped file matches the demo; replace it with your own.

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
      "description": "Ask questions about your own notes.",
      "paths": ["/home/user/code/rag-notes"],
      "models": ["llama3.1:8b"],
      "links": [{"label": "Open WebUI", "url": "http://localhost:3000"}],
      "summary": "A paragraph about the whole project, in plain language.",
      "tech": ["Python", "Ollama", "sqlite-vec"],
      "started": "2026-06-01",
      "updates": [{"date": "2026-10-15", "text": "Better search results."}],
      "color": 3
    }
  ]
}
```

- Each project needs only `slug` and `name`.
- `tech` lists the specific languages, frameworks and libraries shown under "Built with". Leave out generic tools; if `tech` is empty, the toggle is hidden.
- `home` defaults to `/home/user`. Sessions run in it are shown as "Home directory".
- `started` sets an earlier start date than the git or AI history shows.
- `color` picks an accent from 1 to 8 (0 is neutral grey). Leave it out to assign colors by position.
- A quick link with `host` and `container` shows a status dot for that container.

### `config/pricing.json`

Model prices in USD per 1M tokens. A model ID matches the longest configured `match` prefix.

```json
{"models": [{"match": "claude-sonnet-4", "label": "Claude Sonnet 4.x", "input": 3.0, "output": 15.0, "cache_read": 0.3}]}
```

`match`, `input` and `output` are required. Cache rates, `long_context` tiers and `fast_multiplier` are described in [ARCHITECTURE.md](ARCHITECTURE.md#pricing-hubsrcpricinghs).

### `config/tokens.json`

Maps bearer tokens to host names; each token may only post data for its own host. Set `HUB_TOKENS` to use a different path.

```json
{"replace-with-a-long-random-token": "workstation"}
```

### Environment variables

| Variable | Default | Description |
|---|---|---|
| `HUB_PORT` | `8000` | HTTP listen port |
| `HUB_BIND` | `127.0.0.1` | Comma-separated bind addresses. Each binds independently and is retried every 5 s if it fails (e.g. a VPN address that isn't up yet at boot) |
| `HUB_ALLOWED_HOSTS` | (none) | Comma-separated host names you open the hub by. IP addresses and `localhost` always work; any other `Host` gets 421, which blocks DNS rebinding |
| `HUB_DB` | `hub.db` | SQLite database path |
| `HUB_CONFIG` | `../config` | Directory with `projects.json` and `pricing.json` |
| `HUB_TOKENS` | `$HUB_CONFIG/tokens.json` | Tokens file |
| `HUB_STATIC` | `static` | Static assets directory |
| `HUB_HOSTS` | `workstation` | Comma-separated hosts, in dashboard order |
| `TZ` | system zone | Time zone for day buckets and "Today" |

## Collector

Each machine runs `collector/dev_hub_collect.py`, a Python 3 script with no dependencies outside the standard library. Every 5 minutes it:

- posts the Claude Code and Antigravity usage that is new or changed since the last run;
- reports git state for each project path on that machine;
- posts a host snapshot: system metrics, service checks, Docker containers and Ollama models.

Create `~/.config/dev-hub/collector.json`:

```json
{
  "hub": "http://127.0.0.1:8000",
  "token": "replace-with-a-long-random-token",
  "host": "workstation",
  "mounts": ["/"],
  "docker": true,
  "services": [{"name": "Open WebUI", "url": "http://127.0.0.1:3000/health"}]
}
```

- `host` must match the host name the token maps to in `tokens.json`.
- `mounts` lists the filesystems to report disk usage for (default `["/"]`).
- `docker` (default `false`) reads containers with `docker ps -a`.
- `services` are health checks: HTTP (`url`, optional `accept_4xx`), TCP (`tcp`, `"host:port"`), or systemd unit (`systemd`, optional `user: true`).
- `ollama` sets the Ollama API URL (default `http://127.0.0.1:11434`).

Then install it as a systemd user timer:

```bash
bash collector/install.sh
systemctl --user enable --now dev-hub-collect.timer
```

`install.sh` copies the collector to `~/.local/share/dev-hub/collector/` and writes a service and timer that run it every 5 minutes (`Persistent=true`, so missed runs catch up after sleep or reboot).
