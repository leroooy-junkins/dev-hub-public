# Dev Hub Architecture

This document details the architectural design, data pipelines, and internal patterns of **Dev Hub**. It is written for human maintainers and AI coding assistants tasked with modifying, extending, or maintaining this codebase.

---

## 1. System Topology

```
                  +--------------------------------+
                  |       Client Machines          |
                  |                                |
                  |  [ Claude Code ]  [Antigravity]|
                  |         |               |      |
                  |         v               v      |
                  |   ~/.claude/       ~/.gemini/  |
                  |         \               /      |
                  |    [ dev_hub_collect.py ]      |
                  +---------------+----------------+
                                  |
                                  | HTTPS/HTTP POST (Bearer Auth)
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
|  - Attribute to Projects                      - htmx fragments    |
|          |                                             |          |
|          +----------------------+----------------------+          |
|                                 |                                 |
|                                 v                                 |
|                      [ SQLite Engine (WAL) ]                      |
|                         (MVar Connection)                         |
|                                                                   |
+-------------------------------------------------------------------+
```

---

## 2. Core Design Principles

1. **Server-Side Rendered & Dependency-Light**:
   - The user interface uses **Lucid** for type-safe HTML and **htmx** for partial page swaps and interactive filtering.
   - No frontend build tooling, bundlers, or heavy client-side UI libraries.
2. **Read-Only Browser Surface**:
   - All browser routes (`/`, `/usage`, `/projects`, `/hosts`, `/pricing`) are strictly read-only GET requests.
   - Mutations are restricted to authenticated machine collectors pushing to `/api/v1/*`.
3. **Idempotent Ingestion**:
   - Usage events are keyed by `(host, tool, id)`. Re-sending an event updates the record without creating duplicates.
   - Host snapshots replace the previous state per host (`ON CONFLICT(host) DO UPDATE`).
4. **Retroactive Repricing**:
   - Raw token counts are preserved alongside calculated USD costs. Modifying `config/pricing.json` triggers a retroactive recalculation across stored events on server restart without losing historical accuracy.
5. **Standard Library Collectors**:
   - Telemetry scripts in `collector/` use only the Python standard library. They run independently on each host via `systemd` user timers.

---

## 3. Haskell Subsystem (`hub/`)

### File Map
- [`hub/app/Main.hs`](hub/app/Main.hs): Application entrypoint. Loads configuration, initializes database, runs startup repricing, sets up Warp server threads.
- [`hub/src/Api.hs`](hub/src/Api.hs): Type-level Servant API definition.
- [`hub/src/Config.hs`](hub/src/Config.hs): Environment variable parsing with sensible defaults.
- [`hub/src/Db.hs`](hub/src/Db.hs): SQLite interface protected by an `MVar Connection`. Handles transactions, WAL configuration, and SQL aggregations.
- [`hub/src/Html.hs`](hub/src/Html.hs): Servant MIME-type instance for Lucid HTML rendering.
- [`hub/src/Pages.hs`](hub/src/Pages.hs): UI page templates (Overview, Usage, Projects, Hosts, Pricing) and formatting helpers.
- [`hub/src/Pricing.hs`](hub/src/Pricing.hs): Model pricing resolver using longest-prefix matching.
- [`hub/src/Registry.hs`](hub/src/Registry.hs): Project attribution engine matching session working directories to project paths.
- [`hub/src/Types.hs`](hub/src/Types.hs): Domain types with permissive JSON decoders.

### Database Architecture (`hub/src/Db.hs`)
The database uses SQLite in WAL (`Write-Ahead Logging`) mode with `NORMAL` synchronous flags and a 5-second busy timeout. Concurrency is managed via a single `MVar Connection`:
```haskell
newtype Db = Db (MVar Connection)

withConn :: Db -> (Connection -> IO a) -> IO a
withConn (Db mv) = withMVar mv
```
Since write traffic consists of periodic batch posts (every few minutes per host) and read traffic is interactive page visits, serializing connection access via `withMVar` avoids write-lock contention entirely while keeping memory usage under 20 MB.

#### Primary Tables
- `usage_events`: Individual LLM request records including token breakdowns (input, output, cache read, cache write 5m/1h, thinking), model ID, project attribution, and estimated cost.
- `snapshots`: The most recent system, Ollama, container, and git repository state for each host stored as raw JSON.
- `ingest_log`: Timestamp and count tracking for recent ingest batches per host.

### Project Attribution Engine (`hub/src/Registry.hs`)
When an AI assistant executes within a workspace, its working directory path (`cwd`) is captured. The hub attributes the session to a project by checking the path against all registered projects:
1. Candidate project paths are loaded from `config/projects.json`.
2. Paths are indexed sorted in descending order of length (`sortOn (Down . T.length . fst)`).
3. The longest matching path prefix wins:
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

### Pricing Engine (`hub/src/Pricing.hs`)
Costs are calculated based on API list prices per 1M tokens defined in `config/pricing.json`.
- **Longest Prefix Matching**: A request for `claude-sonnet-4-5-20250929` matches against `"match": "claude-sonnet-4"`.
- **Cache Multipliers**: Handles differentiated input caching (e.g. 5-minute ephemeral write vs. 1-hour write vs. cache read).
- **Fast Mode & Long Context Multipliers**: Evaluates dynamic multipliers if request metadata indicates fast execution or token length exceeds configured thresholds.

---

## 4. Telemetry Collector Subsystem (`collector/`)

The collector runs as a non-privileged user script (`collector/dev_hub_collect.py`) driven by a systemd user timer every 5 minutes.

### Components
1. **Claude Code Collector (`collector/claude.py`)**:
   - Inspects `~/.claude/projects/**/*.jsonl`.
   - Tracks file offsets using `[inode, byte_offset]` pairs stored in `~/.local/state/dev-hub/collector.json`.
   - Only processes newly appended lines to prevent re-reading transcripts.
2. **Antigravity Collector (`collector/agy.py`)**:
   - Opens local conversation SQLite databases (`~/.gemini/antigravity-cli/conversations/*.db`) in read-only immutable mode.
   - Directly extracts token usage and model identities from serialized protobuf payloads without needing `.proto` files.
3. **Host Snapshot Generator (`collector/dev_hub_collect.py`)**:
   - `/proc/loadavg` & `/proc/meminfo` for load and memory.
   - `/sys/class/thermal` and `/sys/class/hwmon` for CPU temperatures.
   - `docker ps` JSON streaming for running containers.
   - `http://127.0.0.1:11434/api/ps` for active Ollama model VRAM allocation.
   - Git subprocess queries for repository state (uncommitted changes, unmerged branches, upstream ahead/behind counts).

---

### Demo Seeder (`demo/seed.py`)
Posts fictional usage events and host snapshots through the same `/api/v1/*` endpoints as real collectors, authenticated with `demo/demo-tokens.json`. Every (machine, day) pair seeds its own RNG, so history is reproducible and re-posting is idempotent. While running it adds a live session stream and refreshes snapshots every `DEMO_INTERVAL` seconds. Its project list mirrors `config/projects.json`.

---

## 5. How to Extend

### Adding a New AI Assistant Parser
To add support for a new AI tool (e.g., `toolx`):

1. **Create the Parser**: Add `collector/toolx.py`:
   ```python
   def collect(home_dir: pathlib.Path, state: dict) -> tuple[list[dict], dict]:
       # Extract events matching the schema:
       # {"id": str, "session": str, "ts": ISO8601, "model": str,
       #  "project": str, "input": int, "output": int, "cache_read": int, ...}
       return events, new_state
   ```
2. **Invoke in Collector**: Import and call `toolx.collect` in `collector/dev_hub_collect.py`:
   ```python
   xevs, new_state = toolx.collect(HOME, state.get("toolx", {}))
   push_usage(cfg, state, "toolx", xevs)
   ```
3. **Map Display Name**: Update `toolName` in `hub/src/Pages.hs`:
   ```haskell
   toolName = \case
     "claude" -> "Claude Code"
     "agy"    -> "Antigravity"
     "toolx"  -> "ToolX"
     t        -> t
   ```

### Adding a New Web Page
1. Add route to `API` in `hub/src/Api.hs`:
   ```haskell
   :<|> "custom" :> Get '[HTML] (Html ())
   ```
2. Add navigation item in `Pages.hs`:
   ```haskell
   navItems = [ ..., ("/custom", "Custom") ]
   ```
3. Implement `customPage :: Env -> IO (Html ())` in `hub/src/Pages.hs`.
4. Connect the handler in `server` in `hub/app/Main.hs`.

---

## 6. Security & Isolation Guardrails

- **Token Authentication**: All write endpoints require `Authorization: Bearer <token>`. The bearer token is checked against `tokens.json`.
- **Host Impersonation Prevention**: If token `A` belongs to host `"node1"`, an ingest payload claiming `"host": "node2"` is rejected with HTTP 403.
- **Zero Inbound Network Surface**: Collector nodes do not open inbound ports; they only make outbound HTTPS/HTTP POST requests to the Hub.
- **No Remote Code Execution**: All configurations (`pricing.json`, `projects.json`) are static declarative JSON; no shell expressions or arbitrary templates are executed.
