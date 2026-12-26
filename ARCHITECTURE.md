# Dev Hub Architecture

This document describes the structure, data flow and internal patterns of **Dev Hub**. It is written for maintainers and AI coding assistants modifying or extending the codebase.

---

## 1. System Topology

```
                  +-----------------------------------+
                  |          Client Machines          |
                  |                                   |
                  |  [ Claude Code ]   [ Antigravity ]|
                  |         |                 |       |
                  |         v                 v       |
                  |   ~/.claude/         ~/.gemini/   |
                  |         \                 /       |
                  |      [ dev_hub_collect.py ]       |
                  |   + /proc, /sys, docker, Ollama,  |
                  |     git, HTTP service checks      |
                  +-----------------+-----------------+
                                    |
                                    | HTTP POST (Bearer token)
                                    v
+-------------------------------------------------------------------+
|                           Dev Hub Host                            |
|                                                                   |
|   +-----------------------------------------------------------+   |
|   |                       Warp HTTP Server                    |   |
|   |                     (Servant Application)                 |   |
|   +-----------------------------+-----------------------------+   |
|                                 |                                 |
|          +----------------------+----------------------+          |
|          |                                             |          |
|          v                                             v          |
|  [ Ingest Handlers ]                          [ Page Handlers ]   |
|  - Authenticate Bearer                        - Aggregate data    |
|  - Match & Price Tokens                       - Lucid HTML SSR    |
|  - Attribute to Projects                      - htmx (Usage page) |
|          |                                             |          |
|          +----------------------+----------------------+          |
|                                 |                                 |
|                                 v                                 |
|                      [ SQLite Engine (WAL) ]                      |
|                         (MVar Connection)                         |
|                                                                   |
+-------------------------------------------------------------------+
```

The hub serves plain HTTP. For TLS, put it behind a reverse proxy or reach it over a private network such as a VPN.

---

## 2. Core Design Principles

1. **Server-Side Rendered & Dependency-Light**:
   - Pages are rendered with **Lucid** (type-safe HTML). When a Usage filter changes, **htmx** fetches the full page for the new URL and swaps in only `#results` (`hx-select`), so every URL, cached or not, is a complete page. Other pages are plain page loads.
   - No frontend build tooling, bundlers or client-side UI framework. Static assets are `app.css`, `app.js`, `htmx.min.js` and `favicon.svg`.
2. **Read-Only Browser Surface**:
   - All browser routes (`/`, `/usage`, `/projects`, `/hosts`, `/pricing`, `/static`) are unauthenticated GET requests that never write, served only to allowed `Host` names (see [Security](#7-security)); `/healthz` is also unauthenticated GET and is exempt from the `Host` guard so probes need no `Host` header.
   - Writes happen only through authenticated collector posts to `/api/v1/usage` and `/api/v1/snapshot`.
3. **Idempotent Ingestion**:
   - Usage events are keyed by `(host, tool, id)`. A re-sent event replaces the stored row (later transcript lines for the same message carry final token counts).
   - A usage event that fails to parse is skipped and logged; the rest of its batch is still stored, so one bad line can't stall a collector.
   - Host snapshots replace the previous snapshot per host (`ON CONFLICT(host) DO UPDATE`).
4. **Retroactive Repricing and Attribution**:
   - Raw token counts are stored alongside the computed USD cost and project. On startup, every event is repriced and re-attributed, so edits to `config/pricing.json` or `config/projects.json` apply to history after a restart. Only rows whose values change are rewritten.
5. **Standard Library Collectors**:
   - Scripts in `collector/` use only the Python standard library and run on each host from a systemd user timer.

---

## 3. Haskell Subsystem (`hub/`)

### File Map
- [`hub/app/Main.hs`](hub/app/Main.hs): Entry point. Loads configuration (`--check-config` validates it and exits), opens the database, runs startup repricing, wires handlers, wraps them in the `Host` guard, and starts one Warp listener per bind address (each retried independently every 5 s on failure).
- [`hub/src/Api.hs`](hub/src/Api.hs): Type-level Servant API definition.
- [`hub/src/Config.hs`](hub/src/Config.hs): Environment variable parsing with defaults, and tokens file loading.
- [`hub/src/Db.hs`](hub/src/Db.hs): SQLite schema, transactions, ingest upserts, repricing and aggregation queries.
- [`hub/src/Html.hs`](hub/src/Html.hs): Servant `HTML` content type for Lucid.
- [`hub/src/Pages.hs`](hub/src/Pages.hs): Page templates (Overview, Usage, Projects, Hosts, Pricing), alerts and formatting helpers.
- [`hub/src/Pricing.hs`](hub/src/Pricing.hs): Model price resolution by longest prefix and cost calculation.
- [`hub/src/Registry.hs`](hub/src/Registry.hs): Project registry and working-directory attribution.
- [`hub/src/Types.hs`](hub/src/Types.hs): Wire types with permissive JSON decoders (missing fields default, so older or newer collectors are not rejected).

### Database (`hub/src/Db.hs`)
SQLite runs in WAL mode with `synchronous=NORMAL` and a 5-second busy timeout. All access goes through a single connection guarded by an `MVar`:
```haskell
newtype Db = Db (MVar Connection)

withConn :: Db -> (Connection -> IO a) -> IO a
withConn (Db mv) = withMVar mv
```
Writes are small periodic batches (one collector run every 5 minutes per host) and reads are page views, so serializing all access through one connection is sufficient and avoids write-lock contention.

#### Tables
- `usage_events`: One row per model response: token counts (input, output, cache read, cache write 5m/1h, thinking), model ID, session, working directory, attributed project, speed (fast mode) and estimated cost. Indexed by time, session, project, host and model.
- `snapshots`: The latest snapshot per host (system metrics, services, containers, Ollama, git repos), stored as raw JSON and decoded when rendering.
- `ingest_log`: Time and item count of the latest ingest per host and kind (`snapshot`, `usage:claude`, `usage:agy`).

### Project Attribution (`hub/src/Registry.hs`)
Each usage event carries the working directory (`cwd`) its session ran in. The hub maps it to a project slug:
1. Project paths are loaded from `config/projects.json`, with trailing slashes removed.
2. Paths are sorted longest first (`sortOn (Down . T.length . fst)`).
3. A `cwd` equal to `home` maps to `home`; otherwise the first (longest) path that equals or contains `cwd` wins, and anything unmatched maps to `other` ("Unassigned"):
   ```haskell
   attribute :: Registry -> Maybe Text -> Text
   attribute reg (Just cwd0)
     | cwd == regHome reg = homeSlug
     | otherwise = case filter (under . fst) (regIndex reg) of
         ((_, slug) : _) -> slug
         []              -> otherSlug
     where
       cwd = T.dropWhileEnd (== '/') cwd0
       under p = cwd == p || (p <> "/") `T.isPrefixOf` cwd
   ```

### Pricing (`hub/src/Pricing.hs`)
Costs use API list prices in USD per 1M tokens from `config/pricing.json`.
- **Longest prefix matching**: `claude-sonnet-4-5-20250929` matches `"match": "claude-sonnet-4"` unless a longer prefix is configured. Models with no match are stored as unpriced and listed in the Overview alerts and on the Pricing page.
- **Cache rates**: Cache reads, 5-minute cache writes and 1-hour cache writes are priced separately, defaulting to 0.1×, 1.25× and 2× the input rate.
- **Long context**: An optional `long_context` block supplies a second rate set used when the prompt (input plus cache tokens) exceeds its `above` threshold.
- **Fast mode**: `fast_multiplier` scales the total cost of events whose `speed` is `"fast"`.

---

## 4. Collector Subsystem (`collector/`)

`collector/dev_hub_collect.py` runs as an unprivileged user from a systemd user timer every 5 minutes. Its state is kept in `~/.local/state/dev-hub/collector.json` (delete it to resend everything).

### Components
1. **Claude Code (`collector/claude.py`)**:
   - Reads `~/.claude/projects/**/*.jsonl`.
   - Tracks `[inode, bytes consumed]` per file, so each run reads only newly appended lines; a changed inode or truncated file is re-read from the start.
2. **Antigravity (`collector/agy.py`)**:
   - Reads conversation SQLite databases under `~/.gemini/antigravity-cli/conversations/` (CLI) and `~/.gemini/antigravity/conversations/` (IDE), opened read-only (`immutable=1` when no WAL sidecar files are present). Nothing under `~/.gemini` is written.
   - Decodes token usage and model IDs from the stored protobuf payloads without `.proto` files.
   - Only conversations whose database changed are parsed. The collector state keeps each database's size and modification time (including its WAL sidecars) and workspace, keyed by a parser version, and is saved only after the push succeeds. `push_usage` then sends only events whose content digest changed.
3. **Host snapshot (`collector/dev_hub_collect.py`)**:
   - `/proc/loadavg`, `/proc/meminfo`, `/proc/uptime` and `statvfs` on configured mounts for load, memory, uptime and disk usage. Disk totals exclude root-reserved blocks, matching `df`.
   - `/sys/class/thermal` or `/sys/class/hwmon` for CPU temperature.
   - `docker ps -a` for all containers with state and health (only when `docker` is enabled in the collector config).
   - Ollama `/api/ps` (loaded models, VRAM, context length) and `/api/tags` (installed models).
   - Health checks for configured `services` (HTTP `url` with optional `accept_4xx`, TCP `tcp`, or systemd unit `systemd`).
   - Fetches the project slugs and paths from `/api/v1/registry` and runs git queries for each project path present on the machine (branch, changed files, ahead/behind upstream, remote, unmerged branches, recent commits by author date).
   - A failure in one section is recorded in the snapshot's `errors` list instead of aborting the run.

### Demo Seeder (`demo/seed.py`)
Posts fictional usage events and host snapshots through the same `/api/v1/*` endpoints as real collectors, authenticated with `demo/demo-tokens.json`. Each (machine, day) pair seeds its own RNG, so the backfill (`DEMO_BACKFILL_DAYS`, default 150) is reproducible and re-posting is idempotent. While running it adds live sessions and refreshes snapshots every `DEMO_INTERVAL` seconds (default 300); `--once` backfills and exits. Its project list mirrors `config/projects.json`.

---

## 5. API

| Endpoint | Method | Auth | Description |
|---|---|---|---|
| `/` | `GET` | None | Overview: alerts, quick links, machines, AI usage, projects |
| `/usage` | `GET` | None | AI usage tables and time series; query params `tool`, `host`, `window`, `group`, `project`, `model`, `metric` |
| `/projects` | `GET` | None | Project cards, git state and unassigned working directories |
| `/hosts` | `GET` | None | Host metrics, services, containers and Ollama models |
| `/pricing` | `GET` | None | Configured pricing table and unpriced models |
| `/static/*` | `GET` | None | Static assets |
| `/healthz` | `GET` | None | Health check; returns plain-text `ok` (exempt from the `Host` guard) |
| `/api/v1/usage` | `POST` | Bearer | Ingests a batch of AI usage events |
| `/api/v1/snapshot` | `POST` | Bearer | Ingests a host snapshot (system, services, containers, Ollama, git repos) |
| `/api/v1/registry` | `GET` | Bearer | Project slugs and paths for collectors: `{"home", "projects": [{"slug", "paths"}]}` |

---

## 6. How to Extend

Routes are Servant types in `hub/src/Api.hs`, and their handlers live in `hub/app/Main.hs` in the same order. Pages are Lucid functions in `hub/src/Pages.hs`. All database access goes through `withConn` in `hub/src/Db.hs`.

### Adding a New AI Assistant Parser
To add support for a new tool (e.g. `toolx`):

1. **Create the parser**: Add `collector/toolx.py` with a `collect` function that returns events in the usage schema. Both existing parsers read incrementally and hand back state to store after a successful push: `claude.collect(home, offsets)` returns `(events, offsets)` (file offsets), and `agy.collect(home, cache)` returns `(events, cache, parsed)` (per-database signatures). A stateless parser that returns everything also works, because `push_usage` deduplicates by digest.
   ```python
   def collect(home: pathlib.Path) -> list[dict]:
       # {"id": str, "session": str, "ts": ISO8601, "model": str, "project": cwd,
       #  "input": int, "output": int, "cache_read": int,
       #  "cache_write_5m": int, "cache_write_1h": int, "thinking": int}
       return events
   ```
2. **Call it from the collector**: In `main()` in `collector/dev_hub_collect.py`, import the module and push its events:
   ```python
   n = push_usage(cfg, state, "toolx", toolx.collect(HOME))
   ```
   `install.sh` copies every `collector/*.py`, so no installer change is needed.
3. **Show it in the hub**: In `hub/src/Pages.hs`, add a display name to `toolName` (unknown IDs fall back to the raw ID), and add the ID to the hardcoded assistant lists: the Overview usage table (`forM ["claude", "agy"]`), the Usage page tool filter, and the Projects page per-assistant table.
4. **Price its models**: Add entries for the tool's model IDs to `config/pricing.json`.

### Adding a New Web Page
1. Add a route to `API` in `hub/src/Api.hs`:
   ```haskell
   :<|> "custom" :> Get '[HTML] (Html ())
   ```
2. Implement `customPage :: Env -> IO (Html ())` in `hub/src/Pages.hs`.
3. Add a navigation entry to `navItems` in the page layout in `Pages.hs`:
   ```haskell
   navItems = [ ..., ("/custom", "Custom") ]
   ```
4. Add the handler to `server` in `hub/app/Main.hs` at the same position as the route in `API` (Servant matches handlers to routes by order).

---

## 7. Security

- **Token authentication**: The ingest endpoints and `/api/v1/registry` require `Authorization: Bearer <token>`, checked against `tokens.json`. Unknown or missing tokens get HTTP 401.
- **Host binding**: Each token maps to one host. An ingest payload whose `host` differs from the token's host is rejected with HTTP 403.
- **Unauthenticated pages**: Browser pages have no login. The hub binds to `127.0.0.1` by default; set `HUB_BIND` only to addresses on trusted networks.
- **DNS rebinding**: A malicious page can point its own host name at the hub's address and then read pages as a same-origin client. Requests are served only when `Host` is an IP literal, `localhost` or a name in `HUB_ALLOWED_HOSTS`; anything else gets HTTP 421. `/healthz` is exempt so health checks need no `Host`.
- **Minimal registry**: `/api/v1/registry` returns only project slugs and paths, not the display text.
- **No inbound ports on collectors**: Collectors only make outbound requests to the hub.
- **Declarative config**: `pricing.json`, `projects.json` and `tokens.json` are plain JSON; nothing in them is executed.
